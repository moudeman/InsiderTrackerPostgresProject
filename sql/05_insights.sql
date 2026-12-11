-- =====================================================================
-- 05_insights.sql: Digging into what the signals actually tell us
-- CS333 Final Project
-- Matt Oudeman
-- =====================================================================
-- Run 02_signals.sql first. These only read data, so they're safe to run as many times as needed
-- pgAdmin only shows the last result, so highlight one query and hit F5
-- Returns show as percents, so 5.00 means the stock went up 5%
-- Every query uses the same columns so the results are easy to compare side by side:
--   signals, avg, median and % of signals up, for 30 days and then 90 days

-- AVG(CASE WHEN return > 0 THEN 1.0 WHEN return <= 0 THEN 0 END) is a shortcut for "% up".
-- The average of a bunch of 1s and 0s is the share that were 1s, and signals with no return
-- yet come out NULL, so AVG skips them instead of counting them as down


-- ---------------------------------------------------------------------
-- I1: Do the signals beat the stock's own normal return?
-- ---------------------------------------------------------------------

-- D4 compares the signals to every stock in the database. But if insiders mostly buy stocks
-- that were going up anyway, the signal isn't telling us anything new.
-- This compares each signal to the average 30 day return of that same company over the whole
-- 2 years, so excess_30d_pct is how much better (or worse) it did than normal for that stock

WITH company_normal AS (
    SELECT stock_price.company_id,
           AVG(later_price.close_price / stock_price.close_price - 1) AS normal_30d
    FROM stock_price
    JOIN stock_price AS later_price
      ON stock_price.company_id = later_price.company_id
     AND later_price.price_date = stock_price.price_date + 30
    WHERE later_price.close_price / stock_price.close_price < 1000
    GROUP BY stock_price.company_id
)
SELECT signal_type,
       COUNT(return_30d) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(AVG(normal_30d) * 100, 2) AS same_stocks_normal_30d_pct,
       ROUND(AVG(return_30d - normal_30d) * 100, 2) AS excess_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d - normal_30d) AS NUMERIC) * 100, 2) AS median_excess_30d_pct,
       ROUND(AVG(CASE WHEN return_30d > normal_30d THEN 1.0 WHEN return_30d <= normal_30d THEN 0 END) * 100, 1) AS pct_beat_normal
FROM signal
JOIN company_normal
  ON signal.company_id = company_normal.company_id
WHERE return_30d IS NOT NULL
GROUP BY signal_type
ORDER BY signal_type;


-- ---------------------------------------------------------------------
-- I2: Is the average being carried by a few huge winners?
-- ---------------------------------------------------------------------

-- spot is how many signals did worse than this one, divided by (total signals - 1)
-- That puts every signal between 0 (worst) and 1 (best), the same number PERCENT_RANK gave
-- Then I compare the average with everything vs with the top and bottom 5% cut off
-- If the average drops a lot once the extremes are gone, a few big winners were doing the work

WITH ranked AS (
    SELECT signal.return_30d,
           1.0 * COUNT(lower_ret.signal_id) / ((SELECT COUNT(return_30d) FROM signal) - 1) AS spot
    FROM signal
    LEFT JOIN signal AS lower_ret
      ON lower_ret.return_30d < signal.return_30d
    WHERE signal.return_30d IS NOT NULL
    GROUP BY signal.signal_id, signal.return_30d
)
SELECT '1. All signals' AS which_signals,
       COUNT(*) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2) AS median_30d_pct,
       ROUND(MAX(return_30d) * 100, 2) AS best_30d_pct,
       ROUND(MIN(return_30d) * 100, 2) AS worst_30d_pct
FROM ranked
UNION ALL
SELECT '2. Top and bottom 5% cut',
       COUNT(*),
       ROUND(AVG(return_30d) * 100, 2),
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2),
       ROUND(MAX(return_30d) * 100, 2),
       ROUND(MIN(return_30d) * 100, 2)
FROM ranked
WHERE spot BETWEEN 0.05 AND 0.95
UNION ALL
SELECT '3. Only the top 5%',
       COUNT(*),
       ROUND(AVG(return_30d) * 100, 2),
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2),
       ROUND(MAX(return_30d) * 100, 2),
       ROUND(MIN(return_30d) * 100, 2)
FROM ranked
WHERE spot > 0.95;


-- ---------------------------------------------------------------------
-- I3: Does it matter who's buying?
-- ---------------------------------------------------------------------

-- A signal can have several insiders, so first I roll each signal up to one row.
-- MAX over a 1/0 CASE flag is 1 if any insider in that signal had that role, else 0.
-- UPPER(title) LIKE '%CEO%' matches 'ceo', 'CEO' and 'Ceo' the same way, because I upper-case the title first.
-- Then each signal goes in the highest bucket it qualifies for (CEO beats other officer, etc.)

WITH signal_roles AS (
    SELECT signal_transaction.signal_id,
           MAX(CASE WHEN UPPER(insider_role.title) LIKE '%CEO%'
                     OR UPPER(insider_role.title) LIKE '%CHIEF EXECUTIVE%'
                    THEN 1 ELSE 0 END) = 1 AS has_ceo,
           MAX(CASE WHEN insider_role.is_officer THEN 1 ELSE 0 END) = 1 AS has_officer,
           MAX(CASE WHEN insider_role.is_director THEN 1 ELSE 0 END) = 1 AS has_director,
           MAX(CASE WHEN insider_role.is_ten_pct_owner THEN 1 ELSE 0 END) = 1 AS has_big_owner
    FROM signal_transaction
    JOIN insider_transaction
      ON signal_transaction.transaction_id = insider_transaction.transaction_id
    JOIN filing
      ON insider_transaction.filing_id = filing.filing_id
    JOIN insider_role
      ON filing.insider_id = insider_role.insider_id
     AND filing.company_id = insider_role.company_id
    GROUP BY signal_transaction.signal_id
)
SELECT CASE
           WHEN has_ceo THEN '1. CEO bought'
           WHEN has_officer THEN '2. Other officer bought (CFO, COO, etc.)'
           WHEN has_director THEN '3. Directors only'
           WHEN has_big_owner THEN '4. 10% owner only'
           ELSE '5. Role not listed'
       END AS who_bought,
       COUNT(return_30d) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2) AS median_30d_pct,
       ROUND(AVG(CASE WHEN return_30d > 0 THEN 1.0 WHEN return_30d <= 0 THEN 0 END) * 100, 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_90d) AS NUMERIC) * 100, 2) AS median_90d_pct,
       ROUND(AVG(CASE WHEN return_90d > 0 THEN 1.0 WHEN return_90d <= 0 THEN 0 END) * 100, 1) AS pct_up_90d
FROM signal
JOIN signal_roles
  ON signal.signal_id = signal_roles.signal_id
WHERE return_30d IS NOT NULL
GROUP BY who_bought
ORDER BY who_bought;


-- ---------------------------------------------------------------------
-- I4: Size of the buy, 30 and 90 days
-- ---------------------------------------------------------------------

-- Same idea as D5 but with the median and the 90 day columns too

SELECT CASE
           WHEN total_value < 100000 THEN '1. Under $100K'
           WHEN total_value < 1000000 THEN '2. $100K to $1M'
           WHEN total_value < 10000000 THEN '3. $1M to $10M'
           ELSE '4. $10M or more'
       END AS buy_size,
       COUNT(return_30d) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2) AS median_30d_pct,
       ROUND(AVG(CASE WHEN return_30d > 0 THEN 1.0 WHEN return_30d <= 0 THEN 0 END) * 100, 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_90d) AS NUMERIC) * 100, 2) AS median_90d_pct,
       ROUND(AVG(CASE WHEN return_90d > 0 THEN 1.0 WHEN return_90d <= 0 THEN 0 END) * 100, 1) AS pct_up_90d
FROM signal
WHERE return_30d IS NOT NULL
GROUP BY buy_size
ORDER BY buy_size;


-- ---------------------------------------------------------------------
-- I5: What did the stock do in the 30 days BEFORE the insiders bought?
-- ---------------------------------------------------------------------

-- Each lookup LEFT JOINs candidate closes, MAX(price_date) picks the
-- latest date in its window, then a join back gets that close: now =
-- on/before signal date, then = about 30 days earlier (within a week,
-- same rule as 02). prior_30d = move going into the buy; a signal
-- with no close in either window drops out at the join back.

WITH now_dates AS (
    SELECT signal.signal_id, signal.company_id, signal.return_30d,
           signal.return_90d, MAX(candidate.price_date) AS now_date
    FROM signal
    LEFT JOIN stock_price AS candidate ON candidate.company_id = signal.company_id
     AND candidate.price_date <= signal.signal_date
     AND candidate.price_date > signal.signal_date - 7
    WHERE signal.return_30d IS NOT NULL
    GROUP BY signal.signal_id, signal.company_id, signal.return_30d, signal.return_90d
), then_dates AS (
    SELECT signal.signal_id, MAX(candidate.price_date) AS then_date
    FROM signal
    LEFT JOIN stock_price AS candidate ON candidate.company_id = signal.company_id
     AND candidate.price_date <= signal.signal_date - 30
     AND candidate.price_date > signal.signal_date - 37
    WHERE signal.return_30d IS NOT NULL
    GROUP BY signal.signal_id
), before_buy AS (
    SELECT now_dates.return_30d, now_dates.return_90d,
           price_now.close_price / price_then.close_price - 1 AS prior_30d
    FROM now_dates
    JOIN then_dates ON then_dates.signal_id = now_dates.signal_id
    JOIN stock_price AS price_now ON price_now.company_id = now_dates.company_id
     AND price_now.price_date = now_dates.now_date
    JOIN stock_price AS price_then ON price_then.company_id = now_dates.company_id
     AND price_then.price_date = then_dates.then_date
)
SELECT CASE
           WHEN prior_30d < -0.20 THEN '1. Fell 20%+ before the buy'
           WHEN prior_30d < 0 THEN '2. Fell 0 to 20%'
           WHEN prior_30d < 0.20 THEN '3. Rose 0 to 20%'
           ELSE '4. Rose 20%+ before the buy'
       END AS move_before_buy,
       COUNT(return_30d) AS signals,
       ROUND(AVG(return_30d) * 100, 2) AS avg_30d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_30d) AS NUMERIC) * 100, 2) AS median_30d_pct,
       ROUND(AVG(CASE WHEN return_30d > 0 THEN 1.0 WHEN return_30d <= 0 THEN 0 END) * 100, 1) AS pct_up_30d,
       ROUND(AVG(return_90d) * 100, 2) AS avg_90d_pct,
       ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY return_90d) AS NUMERIC) * 100, 2) AS median_90d_pct,
       ROUND(AVG(CASE WHEN return_90d > 0 THEN 1.0 WHEN return_90d <= 0 THEN 0 END) * 100, 1) AS pct_up_90d
FROM before_buy
GROUP BY move_before_buy
ORDER BY move_before_buy;


-- ---------------------------------------------------------------------
-- I6: Does it hold up over time, or was it one lucky stretch?
-- ---------------------------------------------------------------------

-- DATE_TRUNC('quarter', date) rounds a date down to the start of its quarter, so every date
-- in Oct to Dec 2025 becomes 2025-10-01. That lets me group by quarter.
-- market_30d is the average 30 day return of every stock in the database that quarter,
-- so each quarter's signals get compared to how everything else did at the same time
-- market_30d is only one number per quarter, but since I'm grouping, Postgres needs it inside
-- an aggregate, so MAX() just hands back that one number

WITH market AS (
    SELECT DATE_TRUNC('quarter', stock_price.price_date) AS quarter,
           AVG(later_price.close_price / stock_price.close_price - 1) AS market_30d
    FROM stock_price
    JOIN stock_price AS later_price
      ON stock_price.company_id = later_price.company_id
     AND later_price.price_date = stock_price.price_date + 30
    WHERE later_price.close_price / stock_price.close_price < 1000
    GROUP BY DATE_TRUNC('quarter', stock_price.price_date)
)
SELECT CAST(market.quarter AS DATE) AS quarter_start,
       COUNT(signal.return_30d) AS signals,
       ROUND(AVG(signal.return_30d) * 100, 2) AS signal_avg_30d_pct,
       ROUND(MAX(market.market_30d) * 100, 2) AS everything_avg_30d_pct,
       ROUND((AVG(signal.return_30d) - MAX(market.market_30d)) * 100, 2) AS signal_minus_everything,
       ROUND(AVG(CASE WHEN signal.return_30d > 0 THEN 1.0 WHEN signal.return_30d <= 0 THEN 0 END) * 100, 1) AS pct_up_30d
FROM signal
JOIN market
  ON DATE_TRUNC('quarter', signal.signal_date) = market.quarter
WHERE signal.return_30d IS NOT NULL
GROUP BY market.quarter
ORDER BY market.quarter;
