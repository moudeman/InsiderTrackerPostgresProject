-- =====================================================================
-- 03_demo.sql: Demo and analysis queries for imclass presentation
-- CS333 Final Project
-- Matt Oudeman
-- =====================================================================

-- Run 02_signals.sql first
-- These only read data (except D7, which is supposed to fail), so they can be run as many times as needed
-- pgAdmin only shows the last result, so highlight one query and hit F5
-- Returns show as percents, so 5.00 means the stock went up 5%


-- ---------------------------------------------------------------------
-- D1: Proof everything is loaded, row counts for every table
-- ---------------------------------------------------------------------

-- UNION ALL stacks one count per table into a single result

SELECT 'company' AS table_name, COUNT(*) AS row_count FROM company
UNION ALL SELECT 'insider', COUNT(*) FROM insider
UNION ALL SELECT 'insider_role', COUNT(*) FROM insider_role
UNION ALL SELECT 'filing', COUNT(*) FROM filing
UNION ALL SELECT 'insider_transaction', COUNT(*) FROM insider_transaction
UNION ALL SELECT 'transaction_code', COUNT(*) FROM transaction_code
UNION ALL SELECT 'stock_price', COUNT(*) FROM stock_price
UNION ALL SELECT 'signal', COUNT(*) FROM signal
UNION ALL SELECT 'signal_transaction', COUNT(*) FROM signal_transaction;


-- ---------------------------------------------------------------------
-- D2: The biggest cluster buy and every purchase behind it
-- ---------------------------------------------------------------------

-- This one goes through the whole schema:
-- signal -> signal_transaction -> insider_transaction -> filing -> insider / insider_role -> company
-- The CTE (WITH) finds the one biggest cluster first, then the main query pulls everything about it
-- insider_role is a LEFT JOIN, which keeps the row even if that insider has no role on file
-- (a regular JOIN would drop them)

WITH biggest_cluster AS (
    SELECT signal_id
    FROM signal
    WHERE signal_type = 'cluster_buy'
    ORDER BY total_value DESC
    LIMIT 1
)
SELECT ticker,
       company_name,
       insider_name,
       title,
       transaction_date,
       filed_date,
       shares,
       price_per_share,
       ROUND(shares * price_per_share, 2) AS dollars
FROM biggest_cluster
JOIN signal ON biggest_cluster.signal_id = signal.signal_id
JOIN company ON signal.company_id = company.company_id
JOIN signal_transaction ON signal.signal_id = signal_transaction.signal_id
JOIN insider_transaction ON signal_transaction.transaction_id = insider_transaction.transaction_id
JOIN filing ON insider_transaction.filing_id = filing.filing_id
JOIN insider ON filing.insider_id = insider.insider_id
LEFT JOIN insider_role ON filing.insider_id = insider_role.insider_id
                      AND filing.company_id = insider_role.company_id
ORDER BY filed_date, insider_name;


-- ---------------------------------------------------------------------
-- D3: The main result, how each signal type did after 30 and 90 days
-- ---------------------------------------------------------------------

-- Median is next to the average because a couple huge winners can drag the average up
-- PERCENTILE_CONT(0.5) WITHIN GROUP is how Postgres finds the median (the 50th percentile)
-- CAST(... AS NUMERIC) is needed so ROUND works on it
-- SUM(CASE WHEN ... THEN 1 ELSE 0 END) counts only the rows that went up
-- NULLIF(..., 0) turns a 0 into NULL so it can't divide by zero

SELECT signal_type,
       COUNT(return_30d) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2) AS median_30d_pct,
       ROUND(100.0 * SUM(CASE WHEN return_30d > 0 THEN 1 ELSE 0 END) / COUNT(return_30d), 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct,
       ROUND(100.0 * SUM(CASE WHEN return_90d > 0 THEN 1 ELSE 0 END) / NULLIF(COUNT(return_90d), 0), 1) AS pct_up_90d
FROM signal
WHERE return_30d IS NOT NULL
GROUP BY signal_type
ORDER BY avg_30d_pct DESC;


-- ---------------------------------------------------------------------
-- D4: The baseline, what a normal 30 and 90 day return looks like for these same stocks
-- ---------------------------------------------------------------------

-- Compares every day's close to the close 30 (or 90) days later, insider buy or not
-- D3 only means something if it beats this
-- stock_price gets joined to a second copy of itself, aka a self join. The second copy needs its
-- own name (later_price) so Postgres knows which copy each column comes from
-- price_date + 30 is date math, Postgres adds 30 days to the date

SELECT '30 days' AS horizon,
       COUNT(*) AS windows,
       ROUND(AVG(later_price.close_price / stock_price.close_price - 1) * 100, 2) AS avg_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY later_price.close_price / stock_price.close_price - 1) AS NUMERIC) * 100, 2) AS median_pct,
       ROUND(100.0 * SUM(CASE WHEN later_price.close_price > stock_price.close_price THEN 1 ELSE 0 END) / COUNT(*), 1) AS pct_up
FROM stock_price
JOIN stock_price AS later_price
  ON stock_price.company_id = later_price.company_id
 AND later_price.price_date = stock_price.price_date + 30
WHERE later_price.close_price / stock_price.close_price < 1000
UNION ALL
SELECT '90 days',
       COUNT(*),
       ROUND(AVG(later_price.close_price / stock_price.close_price - 1) * 100, 2),
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY later_price.close_price / stock_price.close_price - 1) AS NUMERIC) * 100, 2),
       ROUND(100.0 * SUM(CASE WHEN later_price.close_price > stock_price.close_price THEN 1 ELSE 0 END) / COUNT(*), 1)
FROM stock_price
JOIN stock_price AS later_price
  ON stock_price.company_id = later_price.company_id
 AND later_price.price_date = stock_price.price_date + 90
WHERE later_price.close_price / stock_price.close_price < 1000;


-- ---------------------------------------------------------------------
-- D5: Does the size of the buy matter? Signals grouped by dollars spent
-- ---------------------------------------------------------------------

-- The CASE sorts every signal into a size bucket, then GROUP BY groups on that bucket
-- The 1. 2. 3. in front just keeps them in order

SELECT CASE
           WHEN total_value < 100000 THEN '1. Under $100K'
           WHEN total_value < 1000000 THEN '2. $100K to $1M'
           ELSE '3. Over $1M'
       END AS buy_size,
       COUNT(*) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(100.0 * SUM(CASE WHEN return_30d > 0 THEN 1 ELSE 0 END) / COUNT(*), 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct
FROM signal
WHERE return_30d IS NOT NULL
GROUP BY buy_size
ORDER BY buy_size;


-- ---------------------------------------------------------------------
-- D6: Do surprise buys mean more? Quiet companies vs. buying bursts
-- ---------------------------------------------------------------------

-- This was my idea: a company where insiders never buy, then suddenly do, might mean more
-- LAG looks back one row, at the company's last signal,
-- so days_since_previous is how long insiders went without buying
-- Leaving out the first 180 days of data since I don't know what happened before the data starts

WITH signal_gap AS (
    SELECT signal_id,
           signal_date,
           return_30d,
           return_90d,
           signal_date - LAG(signal_date) OVER (PARTITION BY company_id
                                                ORDER BY signal_date) AS days_since_previous
    FROM signal
)
SELECT CASE
           WHEN days_since_previous IS NULL OR days_since_previous > 180 THEN '1. Quiet for 6+ months'
           WHEN days_since_previous > 30 THEN '2. Bought again within 6 months'
           ELSE '3. Burst: bought again within 30 days'
       END AS buying_pattern,
       COUNT(*) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(100.0 * SUM(CASE WHEN return_30d > 0 THEN 1 ELSE 0 END) / COUNT(*), 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct
FROM signal_gap
WHERE return_30d IS NOT NULL
  AND signal_date >= (SELECT MIN(signal_date) FROM signal) + 180
GROUP BY buying_pattern
ORDER BY buying_pattern;


-- ---------------------------------------------------------------------
-- D7: The database protects itself, both of these SHOULD FAIL
-- ---------------------------------------------------------------------

-- Run them one at a time
-- First one breaks a CHECK constraint (a stock can't close at a negative price)
-- Second one breaks a FOREIGN KEY (a filing can't point to a company that doesn't exist)
-- Nothing actually gets saved, Postgres rejects the whole insert
-- (INSERT ... SELECT MIN(...) just grabs a real company/insider id to use)

INSERT INTO stock_price (company_id, price_date, open_price, close_price, volume)
SELECT MIN(company_id), DATE '2030-01-01', 10, -5, 100
FROM company;

INSERT INTO filing (accession_number, company_id, insider_id, form_type, filed_date)
SELECT 'DEMO-0000001', 999999999, MIN(insider_id), '4', DATE '2026-01-01'
FROM insider;


-- =====================================================================
-- Extra queries
-- =====================================================================

-- ---------------------------------------------------------------------
-- B1: Do officer buys beat director buys? (single insider signals only)
-- ---------------------------------------------------------------------

-- The inner query (in FROM, named single_buyer) labels each signal with the insider's role,
-- then the outer query groups by that label
-- DISTINCT makes sure a signal with a few trades by the same person only counts once

SELECT insider_type,
       COUNT(*) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(100.0 * SUM(CASE WHEN return_30d > 0 THEN 1 ELSE 0 END) / COUNT(*), 1) AS pct_up_30d
FROM (
    SELECT DISTINCT signal.signal_id,
           return_30d,
           CASE
               WHEN is_officer AND is_director THEN 'Officer and director'
               WHEN is_officer THEN 'Officer'
               WHEN is_director THEN 'Director'
               WHEN is_ten_pct_owner THEN '10% owner'
               ELSE 'Other'
           END AS insider_type
    FROM signal
    JOIN signal_transaction ON signal.signal_id = signal_transaction.signal_id
    JOIN insider_transaction ON signal_transaction.transaction_id = insider_transaction.transaction_id
    JOIN filing ON insider_transaction.filing_id = filing.filing_id
    JOIN insider_role ON filing.insider_id = insider_role.insider_id
                     AND filing.company_id = insider_role.company_id
    WHERE signal_type = 'single_buy'
      AND return_30d IS NOT NULL
) AS single_buyer
GROUP BY insider_type
ORDER BY avg_30d_pct DESC;


-- ---------------------------------------------------------------------
-- B2: Biggest buyers at each company
-- ---------------------------------------------------------------------

-- rank_in_company = 1 + how many buyers at the same company spent more than this one
-- If two buyers spent the same, they get the same rank
-- Uses the qualifying_purchase view from 02_signals.sql

-- buyer_total: one row per buyer per company, with how many buys and how much they spent in total
WITH buyer_total AS (
    SELECT ticker,
           insider.insider_id,
           insider_name,
           COUNT(*) AS purchases,
           SUM(dollars) AS total_dollars
    FROM qualifying_purchase
    JOIN insider ON qualifying_purchase.insider_id = insider.insider_id
    JOIN company ON qualifying_purchase.company_id = company.company_id
    GROUP BY ticker, insider.insider_id, insider_name
),
-- ranked: 1 + how many buyers at the same company spent more than this one
ranked AS (
    SELECT buyer_total.ticker,
           buyer_total.insider_name,
           buyer_total.purchases,
           buyer_total.total_dollars,
           COUNT(bigger.insider_id) + 1 AS rank_in_company
    FROM buyer_total
    LEFT JOIN buyer_total AS bigger
      ON bigger.ticker = buyer_total.ticker
     AND bigger.total_dollars > buyer_total.total_dollars
    GROUP BY buyer_total.ticker, buyer_total.insider_id,
             buyer_total.insider_name, buyer_total.purchases,
             buyer_total.total_dollars
)
SELECT ticker,
       rank_in_company,
       insider_name,
       purchases,
       ROUND(total_dollars, 2) AS dollars_bought
FROM ranked
WHERE rank_in_company <= 3
ORDER BY dollars_bought DESC
LIMIT 15;


-- ---------------------------------------------------------------------
-- B3: Which sectors do best after a cluster buy? (5+ signals only)
-- ---------------------------------------------------------------------

-- HAVING filters after grouping (WHERE filters before), so sectors with under 5 signals get dropped

SELECT sector,
       COUNT(*) AS cluster_buys,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct
FROM signal
JOIN company ON signal.company_id = company.company_id
WHERE signal_type = 'cluster_buy'
  AND return_30d IS NOT NULL
GROUP BY sector
HAVING COUNT(*) >= 5
ORDER BY avg_30d_pct DESC;
