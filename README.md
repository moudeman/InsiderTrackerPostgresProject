# Insider Trading Signal Tracker

A PostgreSQL database that tracks SEC insider trading. It stores Form 4 filings
(executives and directors buying or selling their own company's stock), links each
trade to the company and its daily stock prices, and flags patterns like several
insiders buying the same stock within a short window.

The goal is to measure whether insider-buying signals are followed by
above-average returns over the next 30 and 90 days.

Built for CS 333 at Butler University.

## Data sources

- [SEC Insider Transactions Data Sets](https://www.sec.gov/dera/data/form-345): Forms 3, 4 and 5, published quarterly
- Daily stock prices from Yahoo Finance via the `yfinance` Python library

500 companies, 29,393 Form 4 filings, 51,713 insider transactions, and about
233,000 daily price rows, covering 2024 Q4 to 2026 Q3. The 500 companies were
picked by ranking companies by how many different insiders made open-market
purchases and taking the top 500, so this is not a random sample and it is not
the S&P 500.

## Project layout

```
sql/01_schema.sql               Creates all 9 tables and seeds the transaction codes
sql/02_signals.sql              Builds buy signals and their 30/90 day returns
sql/03_demo.sql                 Demo queries, including the main result by signal type
sql/04_postgres_features.sql    Materialized view, EXPLAIN ANALYZE, price vs 60-day average
sql/05_insights.sql             Follow-up questions: who bought, buy size, timing, quarters
python/                         Scripts that download and load the data
data/                           Raw downloaded files (which aren't committed to GitHub)
```

## Setup

1. Create a PostgreSQL database named `insider_tracker`
2. Run `sql/01_schema.sql` against it
3. Install Python packages: `pip install -r python/requirements.txt`
4. Run the Python loader, then `sql/02_signals.sql`
5. Run the queries in `sql/03_demo.sql`, `sql/04_postgres_features.sql`, and
   `sql/05_insights.sql`

## How a signal works

Only code P open-market purchases with a price count. Purchases at the same
company are grouped with a rolling 10-day window: if more than 10 days pass
since the previous purchase, a new signal starts. 15,108 purchases became
2,635 signals: 805 cluster buys (3 or more different insiders), 440 pair buys
(2), and 1,390 single buys (1). The signal date is the last filing date in the
window, and returns are measured from the first close after that date.

## Results

Following insider buys did not beat the baseline at 30 days. Across all 2,519
signals with a 30-day return, the average was about 0.29% with about 47% up,
against a 0.56% baseline for the same stocks. At 90 days, pair buys averaged
3.95% and single buys 3.19% against a 1.76% baseline, while cluster buys
averaged 0.78%. Buying more than 10% above the stock's 60-day average returned
7.78% at 90 days, so buying into strength did better than buying the dip in
this data. No significance testing was done, and this is not investment advice.

## SQL I used, and rewriting it to class concepts

I used Claude for help while building the first version of this project, and
some of the SQL it suggested used techniques we had not covered in CS 333.
I did not want to submit code I could not explain, so I went back through the
queries and rewrote them to fit the concepts from class, even where the class
version is longer, more redundant, or a little slower.

What changed:

- Signal grouping: window functions (LAG and a running SUM) became a
  self join + MAX that finds each buy day's previous buy day. Signals are
  named by their start date.
- Price lookups: correlated subqueries and JOIN LATERAL became LEFT JOIN
  with MIN/MAX to find the right trading day, then a join back to get
  that day's close.
- Ranking buyers: RANK() became 1 + a count of buyers at the same company
  who spent more.
- Outlier check: PERCENT\_RANK() became a count of signals with a worse
  return, divided by the total minus 1.
- Role flags: BOOL\_OR and ILIKE became MAX(CASE ... THEN 1 ELSE 0 END) = 1
  and UPPER(title) LIKE.

The SQL that is left is mostly joins (including self-joins), GROUP BY, HAVING,
aggregates, CASE buckets, subqueries, and CTEs. Window functions only appear
where they were a promised Postgres feature: the 60-day moving average,
LEAD for the next close, and LAG for a company's last signal date. I also use
PERCENTILE\_CONT for medians, a materialized view with an index, and
EXPLAIN ANALYZE (184.96 ms to compute the moving average live, 27.50 ms to
read it from the materialized view).

Before pushing the rewrites, I ran the original queries on Neon and saved the
results, then ran the rewritten files and checked that every result matched
exactly, including the signal counts (2,635 signals, 2,519 with a 30-day
return, 2,336 with a 90-day return) and the materialized view row count
(233,301). The numbers above are from those verified runs.
