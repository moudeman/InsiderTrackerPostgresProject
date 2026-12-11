-- =====================================================================
-- 04_postgres_features.sql: The Postgres features from my proposal
-- CS333 Final Project
-- Matt Oudeman
-- =====================================================================

-- My proposal was to use Postgres features to analyze things like % change against the
-- 60 day moving average. This file does that with a MATERIALIZED VIEW, window functions,
-- LEAD, INTERVAL and EXPLAIN ANALYZE.

-- Run P1 once (it builds and saves the materialized view in the database).
-- After that P2 - P4 can be run as many times as needed, highlight one and hit F5.


-- ---------------------------------------------------------------------
-- P1: Build the 60 day moving average as a MATERIALIZED VIEW
-- ---------------------------------------------------------------------

-- A regular VIEW reruns its query every time it's used. A MATERIALIZED VIEW runs it once
-- and saves the results like a real table. That's worth it here because the 60 day average
-- for every company on every day (230K+ rows) is slow to recompute every single time.

-- ma_60:        AVG as a window function over the current day and the 59 trading days before it
--               (ROWS BETWEEN 59 PRECEDING AND CURRENT ROW = the last 60 rows, so 60 trading days)
-- days_in_avg:  how many days actually went into the average (the first 59 days of a stock have fewer)
-- pct_vs_ma60:  how far the close is above or below its 60 day average (-10.00 = 10% below)
-- next_close:   LEAD looks FORWARD one row (LAG looks back), so this is the next trading day's close
-- next_day_pct: the % change from today's close to the next day's close

DROP MATERIALIZED VIEW IF EXISTS price_trend;

CREATE MATERIALIZED VIEW price_trend AS
-- trend: the 60-day average, how many days went into it, and the next close, worked out once each
-- avg_60 is kept unrounded here, so pct_vs_ma60 is worked out from the full-precision average
WITH trend AS (
    SELECT company_id,
           price_date,
           close_price,
           AVG(close_price) OVER (PARTITION BY company_id
                                  ORDER BY price_date
                                  ROWS BETWEEN 59 PRECEDING
                                           AND CURRENT ROW) AS avg_60,
           COUNT(*) OVER (PARTITION BY company_id
                          ORDER BY price_date
                          ROWS BETWEEN 59 PRECEDING
                                       AND CURRENT ROW) AS days_in_avg,
           LEAD(close_price) OVER (PARTITION BY company_id
                                   ORDER BY price_date) AS next_close
    FROM stock_price
)
SELECT company_id,
       price_date,
       close_price,
       ROUND(avg_60, 4) AS ma_60,
       days_in_avg,
       ROUND((close_price / avg_60 - 1) * 100, 2) AS pct_vs_ma60,
       next_close,
       ROUND((next_close / close_price - 1) * 100, 2) AS next_day_pct
FROM trend;

-- An index on the materialized view so looking up one company on one date is fast
-- (you can index a materialized view just like a table)

CREATE INDEX idx_price_trend_company_date ON price_trend (company_id, price_date);

-- Quick look at one stock to see it worked

SELECT *
FROM price_trend
WHERE company_id = (SELECT MIN(company_id) FROM price_trend)
  AND days_in_avg = 60
ORDER BY price_date DESC
LIMIT 10;


-- ---------------------------------------------------------------------
-- P2: EXPLAIN ANALYZE, proof the materialized view is faster
-- ---------------------------------------------------------------------

-- EXPLAIN ANALYZE actually runs the query and reports how Postgres did it and how long it took.
-- Run each one and compare the "Execution Time" on the last line.
-- The first recalculates every moving average from scratch, the second reads the saved results.

EXPLAIN ANALYZE
SELECT company_id,
       price_date,
       AVG(close_price) OVER (PARTITION BY company_id
                              ORDER BY price_date
                              ROWS BETWEEN 59 PRECEDING AND CURRENT ROW) AS ma_60
FROM stock_price;

EXPLAIN ANALYZE
SELECT company_id,
       price_date,
       ma_60
FROM price_trend;


-- ---------------------------------------------------------------------
-- P3: Did insiders buy the dip? Returns by where the stock was vs its 60 day average
-- ---------------------------------------------------------------------

-- For each signal, grab the stock's % vs its 60 day average on the filing date
-- (or the last trading day before it, if the filing was on a weekend).

-- latest_trend: for each signal, the latest price_trend date on or before the signal date, within 7 days
-- MAX(price_date) finds that date, then a join back to price_trend gets that row's pct_vs_ma60
-- A signal with no trend row in its window drops out at the join back, the same as before
-- INTERVAL '7 days' is Postgres date math written out, only look back up to a week
-- days_in_avg = 60 skips stocks that didn't have a full 60 days of history yet

WITH latest_trend AS (
    SELECT signal.signal_id, signal.company_id, signal.return_30d,
           signal.return_90d, MAX(candidate.price_date) AS trend_date
    FROM signal
    LEFT JOIN price_trend AS candidate
      ON candidate.company_id = signal.company_id
     AND candidate.price_date <= signal.signal_date
     AND candidate.price_date > signal.signal_date - INTERVAL '7 days'
     AND candidate.days_in_avg = 60
    WHERE signal.return_30d IS NOT NULL
    GROUP BY signal.signal_id, signal.company_id,
             signal.return_30d, signal.return_90d
)
SELECT CASE
           WHEN trend.pct_vs_ma60 < -10
               THEN '1. More than 10% below its 60 day avg'
           WHEN trend.pct_vs_ma60 < 0 THEN '2. 0 to 10% below'
           WHEN trend.pct_vs_ma60 < 10 THEN '3. 0 to 10% above'
           ELSE '4. More than 10% above'
       END AS price_vs_60_day_avg,
       COUNT(*) AS signals,
       ROUND(AVG(latest_trend.return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(100.0 * SUM(CASE WHEN latest_trend.return_30d > 0
                              THEN 1 ELSE 0 END) / COUNT(*), 1)
           AS pct_up_30d,
       ROUND(AVG(latest_trend.return_90d) * 100, 2) AS avg_90d_pct
FROM latest_trend
JOIN price_trend AS trend
  ON trend.company_id = latest_trend.company_id
 AND trend.price_date = latest_trend.trend_date
 AND trend.days_in_avg = 60
GROUP BY price_vs_60_day_avg
ORDER BY price_vs_60_day_avg;


-- ---------------------------------------------------------------------
-- P4: Keeping the materialized view up to date
-- ---------------------------------------------------------------------

-- A materialized view doesn't update itself when new prices get loaded.
-- After running load_data.py again, this recalculates and saves it.

REFRESH MATERIALIZED VIEW price_trend;


-- ---------------------------------------------------------------------
-- About COPY (from my proposal)
-- ---------------------------------------------------------------------

-- COPY is Postgres's bulk loading command. I ended up loading through Python (psycopg2's
-- execute_values, which sends thousands of rows per INSERT) because the SEC files needed
-- cleaning first. pgAdmin's Import/Export Data option (right-click a table) uses COPY to
-- export or load a CSV.
