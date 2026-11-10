# Insider Trading Signal Tracker

A PostgreSQL database that tracks SEC insider trading. It stores Form 4 filings
(executives and directors buying or selling their own company's stock), links each
trade to the company and its daily stock prices, and flags patterns like several
insiders buying the same stock within a short window. 

The goal is to measure whether
insider-buying signals are followed by above-average returns over the next 30 days.

Built for CSCI 333 at Butler University.

## Data sources
- [SEC Insider Transactions Data Sets](https://www.sec.gov/dera/data/form-345): Forms 3, 4 and 5, published quarterly
- Daily stock prices from Yahoo Finance via the `yfinance` Python library

## Project layout
```
sql/01_schema.sql     Creates all 9 tables and seeds the transaction codes
python/               Scripts that download and load the data
data/                 Raw downloaded files (Which arent committed to GitHub)
```

## Setup
1. Create a PostgreSQL database named `insider_tracker`
2. Run `sql/01_schema.sql` against it
3. Install Python packages: `pip install -r python/requirements.txt`
