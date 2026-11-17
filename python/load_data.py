"""
load_data.py: loads SEC insider trades and daily stock prices into the
insider_tracker database.

BEFORE YOU RUN IT
1. Download the quarterly zip files from
   https://www.sec.gov/dera/data/form-345
   (for example 2024q4_form345.zip through 2026q3_form345.zip)
   and put them in the project's data/ folder. Don't unzip them.
2. Make sure .env in the project folder has your DATABASE_URL line.
3. Make sure sql/01_schema.sql has already been run on the database.

RUN IT (from the project folder)
    python python/load_data.py

It's safe to run again. Filings already in the database are skipped, prices
are only downloaded for companies that don't have any yet, and sectors are
only looked up where they're still missing. So if it stops partway (for
example Yahoo Finance starts rate-limiting), just run it again later.
"""

import glob
import os
import sys
import time
import zipfile
from datetime import date, timedelta
from pathlib import Path

import pandas as pd
import psycopg2
from psycopg2.extras import execute_values
from dotenv import load_dotenv


# ---------------------------------------------------------------------------
# Settings: the only part you should need to change
# ---------------------------------------------------------------------------

# Leave empty to auto-pick the companies with the most insiders buying.
# Or list your own, e.g. ["AAPL", "JPM", "XOM"].
TICKERS = []

# How many companies to auto-pick when TICKERS is empty.
# 500 companies over 2 years is roughly 250,000+ price rows and tens of
# thousands of trades, and fits easily in a free Neon database.
# Set to None to load every company that had any insider purchase
# (a few thousand companies; expect a long price download).
TOP_N = 500

# Which SEC forms to load. Form 4 is where insiders report trades.
# Amendments (4/A) are left out on purpose: they restate trades that were
# already reported, so including them would double-count purchases.
FORM_TYPES = {"4"}

FETCH_PRICES = True     # daily prices from Yahoo Finance
REFRESH_PRICES = False  # True = re-download prices for every company
FETCH_SECTORS = True    # sector/industry from Yahoo Finance (about 0.5s per company)

PRICE_BATCH = 50        # tickers per Yahoo Finance request
PRICE_PAUSE = 2         # seconds to wait between price requests
SECTOR_PAUSE = 0.4      # seconds to wait between sector lookups

MAX_PRICE = 1e8         # stock_price columns are NUMERIC(12,4): must be under 100 million
MAX_VOLUME = 9e18       # volume is BIGINT


# ---------------------------------------------------------------------------
# Paths and connection
# ---------------------------------------------------------------------------

PROJECT_DIR = Path(__file__).resolve().parents[1]
DATA_DIR = PROJECT_DIR / "data"
load_dotenv(PROJECT_DIR / ".env")

# Things insiders type in the ticker box that aren't tickers.
NOT_TICKERS = {"NONE", "NA", "N", "NULL", "TBD", "NYSE", "OTC"}

# Every SEC Form 4 transaction code, so the lookup table is complete.
TRANSACTION_CODES = {
    "P": "Open market or private purchase",
    "S": "Open market or private sale",
    "V": "Transaction voluntarily reported earlier than required",
    "A": "Grant or award from the company",
    "D": "Disposition to the issuer",
    "F": "Shares withheld to pay exercise price or taxes",
    "I": "Discretionary transaction",
    "M": "Exercise or conversion of derivative security",
    "C": "Conversion of derivative security",
    "E": "Expiration of short derivative position",
    "H": "Expiration or cancellation of long derivative position",
    "O": "Exercise of out-of-the-money derivative security",
    "X": "Exercise of in-the-money or at-the-money derivative",
    "G": "Gift",
    "L": "Small acquisition",
    "W": "Acquisition or disposition by will or inheritance",
    "Z": "Deposit into or withdrawal from voting trust",
    "J": "Other acquisition or disposition",
    "K": "Transaction in equity swap or similar instrument",
    "U": "Disposition from tender of shares in a change of control",
}


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

def py(value):
    """Turn pandas/numpy values into plain Python values the database accepts."""
    if value is None:
        return None
    try:
        if pd.isna(value):
            return None
    except (TypeError, ValueError):
        pass
    if isinstance(value, pd.Timestamp):
        return value.date()
    if hasattr(value, "item"):  # numpy number
        return value.item()
    return value


def to_date(series):
    """SEC dates look like 05-NOV-2025."""
    return pd.to_datetime(series, format="%d-%b-%Y", errors="coerce")


def to_number(series):
    return pd.to_numeric(series, errors="coerce")


def pad_cik(series):
    """CIKs are 10 digits with leading zeros: 320193 -> 0000320193."""
    return series.astype(str).str.strip().str.zfill(10)


def read_table(zf, name, columns):
    """Read one tab-separated table out of a quarterly SEC zip."""
    match = [n for n in zf.namelist() if Path(n).stem.upper() == name]
    if not match:
        raise ValueError(f"{name} not found in {zf.filename}")
    with zf.open(match[0]) as f:
        df = pd.read_csv(
            f, sep="\t", dtype=str, quoting=3,  # 3 = ignore quote characters
            usecols=lambda c: c.upper() in columns,
            encoding="utf-8", encoding_errors="replace",
        )
    df.columns = [c.upper() for c in df.columns]
    return df


# ---------------------------------------------------------------------------
# Step 1: read the SEC zip files
# ---------------------------------------------------------------------------

def read_sec_files():
    zips = sorted(glob.glob(str(DATA_DIR / "*form345*.zip")))
    if not zips:
        sys.exit(
            f"No SEC zip files found in {DATA_DIR}.\n"
            "Download them from https://www.sec.gov/dera/data/form-345 first."
        )

    subs, owners, trans = [], [], []
    for path in zips:
        print(f"Reading {Path(path).name} ...")
        with zipfile.ZipFile(path) as zf:
            subs.append(read_table(zf, "SUBMISSION", {
                "ACCESSION_NUMBER", "FILING_DATE", "DOCUMENT_TYPE",
                "ISSUERCIK", "ISSUERNAME", "ISSUERTRADINGSYMBOL"}))
            owners.append(read_table(zf, "REPORTINGOWNER", {
                "ACCESSION_NUMBER", "RPTOWNERCIK", "RPTOWNERNAME",
                "RPTOWNER_RELATIONSHIP", "RPTOWNER_TITLE"}))
            trans.append(read_table(zf, "NONDERIV_TRANS", {
                "ACCESSION_NUMBER", "TRANS_DATE", "TRANS_CODE", "TRANS_SHARES",
                "TRANS_PRICEPERSHARE", "SHRS_OWND_FOLWNG_TRANS"}))

    sub = pd.concat(subs, ignore_index=True).drop_duplicates("ACCESSION_NUMBER")
    own = pd.concat(owners, ignore_index=True).drop_duplicates(
        ["ACCESSION_NUMBER", "RPTOWNERCIK"])
    trn = pd.concat(trans, ignore_index=True)
    return sub, own, trn


# ---------------------------------------------------------------------------
# Step 2: clean them up
# ---------------------------------------------------------------------------

def clean(sub, own, trn):
    # Filings: keep Form 4s with a usable ticker
    sub = sub.copy()
    sub["form_type"] = (sub["DOCUMENT_TYPE"].fillna("").str.upper()
                        .str.replace("FORM", "", regex=False).str.strip())
    sub["ticker"] = sub["ISSUERTRADINGSYMBOL"].fillna("").str.upper().str.strip()
    sub["issuer_cik"] = pad_cik(sub["ISSUERCIK"])
    sub["issuer_name"] = sub["ISSUERNAME"].fillna("Unknown").str.strip().str[:150]
    sub["filed_date"] = to_date(sub["FILING_DATE"])
    sub = sub[sub["form_type"].isin(FORM_TYPES)
              & sub["ticker"].str.fullmatch(r"[A-Z]{1,5}")
              & ~sub["ticker"].isin(NOT_TICKERS)
              & sub["filed_date"].notna()]

    # Owners (the insiders)
    own = own.copy()
    own["owner_cik"] = pad_cik(own["RPTOWNERCIK"])
    own["owner_name"] = own["RPTOWNERNAME"].fillna("Unknown").str.strip().str[:150]
    rel = own["RPTOWNER_RELATIONSHIP"].fillna("").str.upper().str.replace(" ", "")
    own["is_director"] = rel.str.contains("DIRECTOR")
    own["is_officer"] = rel.str.contains("OFFICER")
    own["is_ten_pct_owner"] = rel.str.contains("TENPERCENT")
    own["title"] = own["RPTOWNER_TITLE"].str.strip().str[:100]
    own["title"] = own["title"].mask(own["title"] == "")

    # Transactions: keep rows with a code, a sane date and a real share count
    trn = trn.copy()
    trn["code"] = trn["TRANS_CODE"].fillna("").str.upper().str.strip()
    trn["trans_date"] = to_date(trn["TRANS_DATE"])
    trn["shares"] = to_number(trn["TRANS_SHARES"])
    trn["price"] = to_number(trn["TRANS_PRICEPERSHARE"])
    trn["owned_after"] = to_number(trn["SHRS_OWND_FOLWNG_TRANS"])
    # Blank out values that are negative or too big for the table's columns
    trn.loc[(trn["price"] < 0) | (trn["price"] >= 1e8), "price"] = None
    trn.loc[(trn["owned_after"] < 0) | (trn["owned_after"] >= 1e13), "owned_after"] = None
    trn = trn.merge(sub[["ACCESSION_NUMBER", "filed_date"]], on="ACCESSION_NUMBER")
    trn = trn[(trn["code"].str.len() == 1)
              & (trn["shares"] > 0) & (trn["shares"] < 1e13)
              & (trn["trans_date"] >= "2000-01-01")
              & (trn["trans_date"] <= trn["filed_date"])]  # drops typo'd dates

    return sub, own, trn


# ---------------------------------------------------------------------------
# Step 3: decide which companies to load
# ---------------------------------------------------------------------------

def pick_companies(sub, own, trn):
    # One ticker and name per company: whichever it used most often
    counts = (sub.groupby(["issuer_cik", "ticker", "issuer_name"])
              .size().reset_index(name="n")
              .sort_values(["n", "issuer_cik"], ascending=[False, True]))
    companies = counts.drop_duplicates("issuer_cik")
    # If two CIKs claim the same ticker, keep the one with more filings
    companies = companies.drop_duplicates("ticker")

    if TICKERS:
        wanted = {t.upper() for t in TICKERS}
        picked = companies[companies["ticker"].isin(wanted)]
        missing = wanted - set(picked["ticker"])
        if missing:
            print(f"  Not found in the SEC files: {', '.join(sorted(missing))}")
    else:
        # Rank by how many different insiders made open-market purchases
        buys = trn[trn["code"] == "P"][["ACCESSION_NUMBER"]].drop_duplicates()
        buys = (buys.merge(sub[["ACCESSION_NUMBER", "issuer_cik"]])
                    .merge(own[["ACCESSION_NUMBER", "owner_cik"]]))
        ranking = (buys.groupby("issuer_cik")["owner_cik"].nunique()
                   .rename("buyers").reset_index())
        picked = (companies.merge(ranking)
                  .sort_values(["buyers", "issuer_cik"], ascending=[False, True]))
        if TOP_N:
            picked = picked.head(TOP_N)

    preview = ", ".join(picked["ticker"].head(15))
    more = f", ... (+{len(picked) - 15} more)" if len(picked) > 15 else ""
    print(f"  Picked {len(picked)} companies: {preview}{more}")
    return picked[["issuer_cik", "ticker", "issuer_name"]]


# ---------------------------------------------------------------------------
# Step 4: load into the database
# ---------------------------------------------------------------------------

def load_companies(cur, picked):
    rows = [(py(r.issuer_cik), py(r.ticker), py(r.issuer_name))
            for r in picked.itertuples()]
    # DO NOTHING covers both a repeat CIK and a ticker another company already has
    execute_values(cur, """
        INSERT INTO company (cik, ticker, company_name) VALUES %s
        ON CONFLICT DO NOTHING""", rows, page_size=1000)
    cur.execute("SELECT cik, company_id FROM company WHERE cik = ANY(%s)",
                ([r[0] for r in rows],))
    return dict(cur.fetchall())


def load_insiders(cur, own):
    people = own.drop_duplicates("owner_cik", keep="last")
    rows = [(py(r.owner_cik), py(r.owner_name)) for r in people.itertuples()]
    execute_values(cur, """
        INSERT INTO insider (insider_cik, insider_name) VALUES %s
        ON CONFLICT (insider_cik) DO NOTHING""", rows, page_size=1000)
    cur.execute("SELECT insider_cik, insider_id FROM insider WHERE insider_cik = ANY(%s)",
                ([r[0] for r in rows],))
    return dict(cur.fetchall())


def load_roles(cur, own, sub, company_ids, insider_ids):
    pairs = own.merge(sub[["ACCESSION_NUMBER", "issuer_cik", "filed_date"]])
    pairs = pairs.sort_values("filed_date")
    roles = pairs.groupby(["owner_cik", "issuer_cik"]).agg(
        is_director=("is_director", "any"),
        is_officer=("is_officer", "any"),
        is_ten_pct_owner=("is_ten_pct_owner", "any"),
        title=("title", "last"),  # most recent non-empty title
    ).reset_index()
    rows = [(insider_ids[r.owner_cik], company_ids[r.issuer_cik], py(r.title),
             bool(r.is_director), bool(r.is_officer), bool(r.is_ten_pct_owner))
            for r in roles.itertuples()]
    execute_values(cur, """
        INSERT INTO insider_role
            (insider_id, company_id, title, is_director, is_officer, is_ten_pct_owner)
        VALUES %s
        ON CONFLICT (insider_id, company_id) DO UPDATE SET
            title            = COALESCE(EXCLUDED.title, insider_role.title),
            is_director      = insider_role.is_director OR EXCLUDED.is_director,
            is_officer       = insider_role.is_officer OR EXCLUDED.is_officer,
            is_ten_pct_owner = insider_role.is_ten_pct_owner OR EXCLUDED.is_ten_pct_owner""",
        rows, page_size=1000)
    return len(rows)


def load_filings(cur, sub, own, company_ids, insider_ids):
    # Joint filings list several owners; our schema stores one per filing,
    # so the first owner (lowest CIK) is recorded as the filer.
    first_owner = (own.sort_values("owner_cik")
                   .drop_duplicates("ACCESSION_NUMBER")[["ACCESSION_NUMBER", "owner_cik"]])
    filings = sub.merge(first_owner)
    rows = [(py(r.ACCESSION_NUMBER), company_ids[r.issuer_cik],
             insider_ids[r.owner_cik], py(r.form_type), py(r.filed_date))
            for r in filings.itertuples()]
    new = execute_values(cur, """
        INSERT INTO filing (accession_number, company_id, insider_id, form_type, filed_date)
        VALUES %s
        ON CONFLICT (accession_number) DO NOTHING
        RETURNING accession_number, filing_id""", rows, page_size=1000, fetch=True)
    return dict(new)  # only filings that weren't already in the database


def load_codes(cur, trn):
    codes = dict(TRANSACTION_CODES)
    for code in trn["code"].unique():
        codes.setdefault(code, f"Other (code {code})")
    execute_values(cur, """
        INSERT INTO transaction_code (transaction_code, code_description) VALUES %s
        ON CONFLICT (transaction_code) DO NOTHING""", list(codes.items()))


def load_transactions(cur, trn, new_filing_ids):
    trn = trn[trn["ACCESSION_NUMBER"].isin(new_filing_ids)]
    rows = [(new_filing_ids[r.ACCESSION_NUMBER], py(r.code), py(r.trans_date),
             py(r.shares), py(r.price), py(r.owned_after))
            for r in trn.itertuples()]
    if rows:
        execute_values(cur, """
            INSERT INTO insider_transaction
                (filing_id, transaction_code, transaction_date, shares,
                 price_per_share, shares_owned_after)
            VALUES %s""", rows, page_size=2000)
    return len(rows)


# ---------------------------------------------------------------------------
# Step 5: stock prices and sectors from Yahoo Finance
# ---------------------------------------------------------------------------

def download_batch(yf, tickers, start, end):
    """Download one batch of tickers, waiting and retrying if Yahoo pushes back."""
    for attempt in range(3):
        try:
            return yf.download(tickers, start=start, end=end, group_by="ticker",
                               auto_adjust=False, progress=False, threads=True)
        except Exception as e:
            wait = 30 * (attempt + 1)
            print(f"    Yahoo error ({type(e).__name__}); waiting {wait}s and retrying")
            time.sleep(wait)
    return None


def load_prices(conn, cur, company_ids, tickers_by_cik, start):
    import yfinance as yf

    todo = [(tickers_by_cik[cik], cid) for cik, cid in company_ids.items()]
    if not REFRESH_PRICES:
        cur.execute("SELECT DISTINCT company_id FROM stock_price")
        have = {r[0] for r in cur.fetchall()}
        todo = [(t, cid) for t, cid in todo if cid not in have]
    if not todo:
        print("Prices: every company already has prices, skipping.")
        return 0

    end = date.today() + timedelta(days=1)
    print(f"Downloading daily prices for {len(todo)} companies from {start} ...")
    total, no_data = 0, []
    for i in range(0, len(todo), PRICE_BATCH):
        batch = todo[i:i + PRICE_BATCH]
        data = download_batch(yf, [t for t, _ in batch], start, end)
        if data is None or data.empty:
            no_data += [t for t, _ in batch]
            continue

        rows = []
        for ticker, company_id in batch:
            try:
                df = data[ticker] if isinstance(data.columns, pd.MultiIndex) else data
            except KeyError:
                no_data.append(ticker)
                continue
            # Keep days with a real price that fits the table's price columns.
            # Yahoo reports absurd split-adjusted prices (hundreds of millions
            # per share) for a few stocks that did extreme reverse splits.
            df = df[(df["Close"] > 0) & (df["Close"] < MAX_PRICE)]
            if df.empty:
                no_data.append(ticker)
                continue
            for day, r in df.iterrows():
                open_price = py(r["Open"])
                if open_price is not None and not (0 < open_price < MAX_PRICE):
                    open_price = None
                volume = py(r["Volume"])
                if volume is not None and not (0 <= volume < MAX_VOLUME):
                    volume = None
                rows.append((company_id, pd.Timestamp(day).date(),
                             open_price, py(r["Close"]), volume))
        if rows:
            try:
                execute_values(cur, """
                    INSERT INTO stock_price (company_id, price_date, open_price, close_price, volume)
                    VALUES %s
                    ON CONFLICT (company_id, price_date) DO UPDATE SET
                        open_price  = EXCLUDED.open_price,
                        close_price = EXCLUDED.close_price,
                        volume      = EXCLUDED.volume""", rows, page_size=2000)
                conn.commit()  # save progress after every batch
                total += len(rows)
            except psycopg2.Error as e:
                # One bad batch shouldn't stop the run. It gets retried next time.
                conn.rollback()
                print(f"    Skipped this batch (database rejected it): "
                      f"{str(e).strip().splitlines()[0]}")
        print(f"  {min(i + PRICE_BATCH, len(todo))}/{len(todo)} companies, "
              f"{total:,} price rows so far")
        time.sleep(PRICE_PAUSE)

    if no_data:
        print(f"  No Yahoo prices for {len(no_data)} tickers (delisted or renamed): "
              f"{', '.join(no_data[:20])}{' ...' if len(no_data) > 20 else ''}")
    return total


def load_sectors(conn, cur, company_ids):
    import yfinance as yf

    cur.execute("""SELECT company_id, ticker FROM company
                   WHERE sector IS NULL AND company_id = ANY(%s)
                   ORDER BY company_id""", (list(company_ids.values()),))
    todo = cur.fetchall()
    if not todo:
        return
    print(f"Looking up sectors for {len(todo)} companies ...")
    failures = 0
    for n, (company_id, ticker) in enumerate(todo, start=1):
        try:
            info = yf.Ticker(ticker).info or {}
            # "Unknown" marks companies Yahoo has no sector for, so they aren't retried
            cur.execute("UPDATE company SET sector = %s, industry = %s WHERE company_id = %s",
                        (info.get("sector") or "Unknown", info.get("industry"), company_id))
            failures = 0
        except Exception as e:
            problem = f"{type(e).__name__} {e}".lower()
            if "ratelimit" in problem or "too many requests" in problem or "429" in problem:
                failures += 1
                if failures >= 10:
                    conn.commit()
                    print("  Yahoo is rate-limiting sector lookups. Run the script again "
                          "later to fill in the rest.")
                    return
            else:
                # Yahoo doesn't know this ticker (delisted or renamed)
                cur.execute("UPDATE company SET sector = 'Unknown' WHERE company_id = %s",
                            (company_id,))
        if n % 25 == 0:
            conn.commit()
            print(f"  {n}/{len(todo)}")
        time.sleep(SECTOR_PAUSE)
    conn.commit()


# ---------------------------------------------------------------------------
# Run everything
# ---------------------------------------------------------------------------

def main():
    url = os.getenv("DATABASE_URL")
    if not url:
        sys.exit("DATABASE_URL is missing. Check the .env file in the project folder.")

    sub, own, trn = read_sec_files()
    sub, own, trn = clean(sub, own, trn)
    picked = pick_companies(sub, own, trn)

    with psycopg2.connect(url) as conn, conn.cursor() as cur:
        print("Loading SEC data ...")
        company_ids = load_companies(cur, picked)

        # Narrow everything down to the companies that made it into the table
        sub = sub[sub["issuer_cik"].isin(company_ids)]
        trn = trn[trn["ACCESSION_NUMBER"].isin(sub["ACCESSION_NUMBER"])]
        sub = sub[sub["ACCESSION_NUMBER"].isin(trn["ACCESSION_NUMBER"])]  # filings with trades
        own = own[own["ACCESSION_NUMBER"].isin(sub["ACCESSION_NUMBER"])]
        sub = sub[sub["ACCESSION_NUMBER"].isin(own["ACCESSION_NUMBER"])]
        trn = trn[trn["ACCESSION_NUMBER"].isin(sub["ACCESSION_NUMBER"])]
        if trn.empty:
            sys.exit("No matching Form 4 trades found. Check TICKERS or the zip files.")

        insider_ids = load_insiders(cur, own)
        n_roles = load_roles(cur, own, sub, company_ids, insider_ids)
        new_filings = load_filings(cur, sub, own, company_ids, insider_ids)
        load_codes(cur, trn)
        n_trans = load_transactions(cur, trn, new_filings)
        conn.commit()
        print(f"  {len(new_filings):,} new filings and {n_trans:,} transactions loaded")

        n_prices = 0
        if FETCH_PRICES:
            # Prices start a week before the earliest filing in the files
            start = (sub["filed_date"].min() - pd.Timedelta(days=7)).date()
            tickers_by_cik = dict(zip(picked["issuer_cik"], picked["ticker"]))
            n_prices = load_prices(conn, cur, company_ids, tickers_by_cik, start)
            if FETCH_SECTORS:
                load_sectors(conn, cur, company_ids)
        conn.commit()

    print("\nDone.")
    print(f"  companies:        {len(company_ids):,}")
    print(f"  insiders:         {len(insider_ids):,}")
    print(f"  insider roles:    {n_roles:,}")
    print(f"  new filings:      {len(new_filings):,}")
    print(f"  new transactions: {n_trans:,}")
    print(f"  new price rows:   {n_prices:,}")


if __name__ == "__main__":
    main()
