-- =====================================================================
-- 02_signals.sql: Turning insider trades into buy signals
-- CS333 Final Project
-- Matt Oudeman
-- =====================================================================

-- Run this after load_data.py has loaded everything
-- It clears out the signal tables and rebuilds them, so it can be rerun over and over again

-- My rules for what counts as a signal:
--   Only open market buys (code P), meaning the insider spent their own money
--   Buys at the same company stay in one signal until 10+ days go by with no new buy
--   cluster_buy = 3 or more different insiders, pair_buy = 2, single_buy = 1
--   The signal date is the last filing date, because that's when the public actually found out
--     (using the trade date would be biased to info you wouldnt have, measuring from a day nobody knew yet)
--   Returns start at the first close after the filing and get checked 30 and 90 days later


-- ---------------------------------------------------------------------
-- Change made along the way: 90 day returns
-- ---------------------------------------------------------------------

-- The original schema only tracked 30 day returns. Once I started the analysis I wanted
-- to see if the signal held up longer, so I added a 90 day column.

-- NUMERIC(8,4) = 8 digits total, 4 after the decimal (max 9999.9999)
-- returns are stored as decimals, so 0.0800 means the stock went up 8%
ALTER TABLE signal ADD COLUMN IF NOT EXISTS return_90d NUMERIC(8,4);


-- ---------------------------------------------------------------------
-- Step 1: The purchases that count
-- ---------------------------------------------------------------------

-- A VIEW is a saved query that acts like a table. It doesn't store any data, it just reruns the query every time it's used (Screenshot) 
-- I made this a view because the next few steps all need the same filter.

-- The views get dropped first so this file can be rerun. CASCADE also drops anything built
-- on top of them (the second view uses the first one).

DROP VIEW IF EXISTS purchase_signal_group CASCADE;
DROP VIEW IF EXISTS qualifying_purchase CASCADE;

-- price has to be over 0 so I can figure out dollars spent
-- anything over $10 billion is assumed to be a typo in the SEC data, so it gets thrown out
CREATE VIEW qualifying_purchase AS
SELECT transaction_id,
       company_id,
       insider_id,
       filed_date,
       shares * price_per_share AS dollars
FROM insider_transaction
JOIN filing ON insider_transaction.filing_id = filing.filing_id
WHERE transaction_code = 'P'
  AND price_per_share > 0
  AND shares * price_per_share < 10000000000;


-- ---------------------------------------------------------------------
-- Step 2: Group the buys into rolling 10 day signals (gaps and islands)
-- ---------------------------------------------------------------------

-- I work with buy dates first, one row per company per day, then I attach the buys at the end.
-- That way two buys on the same day always land in the same signal.
-- For each buy date I find the company's previous buy date with a LEFT JOIN to a copy of
-- the same dates and MAX. A gap of more than 10 days, or no previous date at all, starts
-- a new signal, and I name each signal by its start date (signal_start).
-- Every buy date then belongs to the latest signal start on or before it, and the signal
-- ends on its last buy date.

CREATE VIEW purchase_signal_group AS

-- purchase_dates: one row per company per day that had a qualifying buy
WITH purchase_dates AS (
    SELECT DISTINCT company_id,
           filed_date
    FROM qualifying_purchase
),

-- previous_dates: for each buy date, the company's most recent buy date before it
-- (LEFT JOIN so a company's first buy date still shows up, with previous_filed NULL)
previous_dates AS (
    SELECT purchase_dates.company_id,
           purchase_dates.filed_date,
           MAX(earlier.filed_date) AS previous_filed
    FROM purchase_dates
    LEFT JOIN purchase_dates AS earlier
      ON earlier.company_id = purchase_dates.company_id
     AND earlier.filed_date < purchase_dates.filed_date
    GROUP BY purchase_dates.company_id, purchase_dates.filed_date
),

-- signal_starts: the dates that start a new signal (first buy, or more than 10 days since the last one)
signal_starts AS (
    SELECT company_id,
           filed_date AS signal_start
    FROM previous_dates
    WHERE previous_filed IS NULL
       OR filed_date - previous_filed > 10
),

-- date_signal: each buy date belongs to the latest signal start on or before it
date_signal AS (
    SELECT purchase_dates.company_id,
           purchase_dates.filed_date,
           MAX(signal_starts.signal_start) AS signal_start
    FROM purchase_dates
    JOIN signal_starts
      ON signal_starts.company_id = purchase_dates.company_id
     AND signal_starts.signal_start <= purchase_dates.filed_date
    GROUP BY purchase_dates.company_id, purchase_dates.filed_date
),

-- signal_ends: the last buy date in each signal
signal_ends AS (
    SELECT company_id,
           signal_start,
           MAX(filed_date) AS signal_end
    FROM date_signal
    GROUP BY company_id, signal_start
)

SELECT qualifying_purchase.transaction_id,
       qualifying_purchase.company_id,
       qualifying_purchase.insider_id,
       qualifying_purchase.filed_date,
       qualifying_purchase.dollars,
       date_signal.signal_start,
       signal_ends.signal_end
FROM qualifying_purchase
JOIN date_signal
  ON date_signal.company_id = qualifying_purchase.company_id
 AND date_signal.filed_date = qualifying_purchase.filed_date
JOIN signal_ends
  ON signal_ends.company_id = date_signal.company_id
 AND signal_ends.signal_start = date_signal.signal_start;


-- ---------------------------------------------------------------------
-- Step 3: Clear out the old signals so this can be rerun
-- ---------------------------------------------------------------------

-- TRUNCATE empties a table all at once (faster than DELETE)
-- RESTART IDENTITY resets the auto numbering so signal_id starts back at 1

TRUNCATE signal_transaction, signal RESTART IDENTITY;


-- ---------------------------------------------------------------------
-- Step 4: One row in signal for each group
-- ---------------------------------------------------------------------

-- INSERT INTO ... SELECT fills the table straight from a query instead of typing in values
-- COUNT(DISTINCT insider_id) is how many different insiders bought, which decides the type
-- (one insider buying 3 times is still a single_buy)

INSERT INTO signal (company_id, signal_date, signal_type, total_value)
SELECT company_id,
       MAX(filed_date),
       CASE
           WHEN COUNT(DISTINCT insider_id) >= 3 THEN 'cluster_buy'
           WHEN COUNT(DISTINCT insider_id) = 2 THEN 'pair_buy'
           ELSE 'single_buy'
       END,
       SUM(dollars)
FROM purchase_signal_group
GROUP BY company_id, signal_start
ORDER BY company_id, signal_start;


-- ---------------------------------------------------------------------
-- Step 5: Link each signal to the buys behind it
-- ---------------------------------------------------------------------

-- signal_transaction is the associative entity between signal and insider_transaction
-- The JOIN here matches on two columns at once (company and date) | Composite Key to denote signals
-- Two signals at the same company can't end on the same date, so company + end date finds the right one

INSERT INTO signal_transaction (signal_id, transaction_id)
SELECT signal_id,
       transaction_id
FROM signal
JOIN purchase_signal_group
  ON signal.company_id = purchase_signal_group.company_id
 AND signal.signal_date = purchase_signal_group.signal_end;


-- ---------------------------------------------------------------------
-- Step 6: 30 and 90 day returns
-- ---------------------------------------------------------------------

-- start_price: first close AFTER the signal date (a filing can come out after the market closes)
-- price_30d / price_90d: first close on or after 30 and 90 days later
-- Each price has to be within 7 days of its target, otherwise the return stays NULL instead of using an old price
-- If a price jumped 1000x it's bad data from Yahoo, so that return stays NULL too
--
-- price_dates finds the first trading day in each window with MIN:
--   start: after the signal date, within 7 days
--   30d / 90d: on or after 30 / 90 days later, within 7 days of target
-- The LEFT JOIN keeps signals with no price in a window; that date
-- is NULL, so the join back finds no price and the return stays NULL.
-- UPDATE ... FROM lets the update pull values from the CTE above, matched on signal_id.
-- CASE with no ELSE leaves the return NULL when the check fails.

WITH price_dates AS (
    SELECT signal.signal_id,
           MIN(CASE WHEN candidate.price_date <= signal.signal_date + 7
                    THEN candidate.price_date END) AS start_date,
           MIN(CASE WHEN candidate.price_date >= signal.signal_date + 30
                     AND candidate.price_date <= signal.signal_date + 37
                    THEN candidate.price_date END) AS date_30d,
           MIN(CASE WHEN candidate.price_date >= signal.signal_date + 90
                    THEN candidate.price_date END) AS date_90d
    FROM signal
    LEFT JOIN stock_price AS candidate
      ON candidate.company_id = signal.company_id
     AND candidate.price_date > signal.signal_date
     AND candidate.price_date <= signal.signal_date + 97
    GROUP BY signal.signal_id
),
price_point AS (
    SELECT signal.signal_id,
           start_price.close_price AS start_price,
           price_30.close_price AS price_30d,
           price_90.close_price AS price_90d
    FROM signal
    JOIN price_dates
      ON price_dates.signal_id = signal.signal_id
    LEFT JOIN stock_price AS start_price
      ON start_price.company_id = signal.company_id
     AND start_price.price_date = price_dates.start_date
    LEFT JOIN stock_price AS price_30
      ON price_30.company_id = signal.company_id
     AND price_30.price_date = price_dates.date_30d
    LEFT JOIN stock_price AS price_90
      ON price_90.company_id = signal.company_id
     AND price_90.price_date = price_dates.date_90d
)
UPDATE signal
SET return_30d = CASE
                     WHEN price_30d / start_price < 1000
                     THEN ROUND(price_30d / start_price - 1, 4)
                 END,
    return_90d = CASE
                     WHEN price_90d / start_price < 1000
                     THEN ROUND(price_90d / start_price - 1, 4)
                 END
FROM price_point
WHERE signal.signal_id = price_point.signal_id
  AND start_price IS NOT NULL;


-- ---------------------------------------------------------------------
-- Step 7: Check that it worked
-- ---------------------------------------------------------------------

-- pgAdmin only shows the last query's output, so all the checks are in one result
-- UNION ALL stacks the results of several queries on top of each other into one table
-- Lines 5 and 6 should match and line 7 should be 0

SELECT 1 AS line, 'signals created' AS check_name, COUNT(*) AS result FROM signal
UNION ALL
SELECT 2, 'cluster_buy signals', COUNT(*) FROM signal WHERE signal_type = 'cluster_buy'
UNION ALL
SELECT 3, 'pair_buy signals', COUNT(*) FROM signal WHERE signal_type = 'pair_buy'
UNION ALL
SELECT 4, 'single_buy signals', COUNT(*) FROM signal WHERE signal_type = 'single_buy'
UNION ALL
SELECT 5, 'purchases that count', COUNT(*) FROM qualifying_purchase
UNION ALL
SELECT 6, 'purchases linked to a signal (should equal line 5)', COUNT(*) FROM signal_transaction
UNION ALL
SELECT 7, 'signals with no purchases (should be 0)', COUNT(*)
FROM signal
WHERE signal_id NOT IN (SELECT signal_id FROM signal_transaction)
UNION ALL
SELECT 8, 'signals with a 30 day return', COUNT(return_30d) FROM signal
UNION ALL
SELECT 9, 'signals with a 90 day return', COUNT(return_90d) FROM signal
ORDER BY line;
