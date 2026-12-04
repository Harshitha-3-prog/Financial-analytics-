-- =====================================================================
-- FA CCA | Roll No. R = 23 | Snowflake worksheet (Parts A-G)
-- Basket: POWERGRID, CIPLA, UPL, VEDL, BHARTIARTL | Benchmark: NSEI | Crypto: XRP_USD
-- Rf 6.3% | VaR 95% (percentile 0.05) | h = 10 days | cap 45%
-- PD 4% | LGD 30% | EAD Rs 10,00,000
-- Tip: select the whole block and use "Run All".
-- =====================================================================
SELECT r.ticker, r.rows_raw, r.duplicate_rows, g.gaps_filled,
       c.rows_after, c.rows_after - 1 AS return_days
FROM (SELECT ticker, COUNT(*) AS rows_raw,
             COUNT(*) - COUNT(DISTINCT trade_date) AS duplicate_rows
      FROM fa_db.market.all_prices GROUP BY ticker) r
JOIN (SELECT ticker, COUNT_IF(close_raw IS NULL AND close IS NOT NULL) AS gaps_filled
      FROM fa_db.market.prices_ff GROUP BY ticker) g ON r.ticker = g.ticker
JOIN (SELECT ticker, COUNT(*) AS rows_after
      FROM fa_db.market.prices_clean GROUP BY ticker) c ON r.ticker = c.ticker
ORDER BY r.ticker;

SELECT ticker, ROUND(MEDIAN(log_ret) * 100, 3) AS median_daily_pct
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL
  AND ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY ticker ORDER BY ticker;
-- ---------- SETUP ----------
CREATE WAREHOUSE IF NOT EXISTS fa_wh WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE;
CREATE DATABASE IF NOT EXISTS fa_db;
CREATE SCHEMA IF NOT EXISTS fa_db.market;
USE WAREHOUSE fa_wh; USE DATABASE fa_db; USE SCHEMA market;

-- ---------- PART A: rows loaded per instrument ----------
SELECT ticker, COUNT(*) AS rows_loaded, MIN(trade_date) AS first_date, MAX(trade_date) AS last_date
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;
-- If trade_date shows as a huge number, the date loaded as nanoseconds. Use
-- TO_TIMESTAMP_NTZ(trade_date/1000000000)::DATE in place of trade_date below.

-- ---------- PART B: cleaning ----------
-- B1. Audit BEFORE cleaning (screenshot this)
SELECT ticker,
       COUNT(*)                                   AS rows_raw,
       COUNT(DISTINCT trade_date)                 AS distinct_dates,
       COUNT(*) - COUNT(DISTINCT trade_date)      AS duplicate_rows,
       COUNT_IF(close IS NULL)                    AS null_close
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;

-- B2. Remove duplicates
CREATE OR REPLACE TABLE fa_db.market.prices_dedup AS
SELECT ticker, trade_date::DATE AS trade_date, open, high, low, close, volume
FROM fa_db.market.all_prices
QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY trade_date) = 1;

-- B3. Forward-fill missing PRICES (never returns)
CREATE OR REPLACE TABLE fa_db.market.prices_ff AS
SELECT ticker, trade_date, open, high, low, volume,
       close AS close_raw,
       LAST_VALUE(close) IGNORE NULLS OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS close
FROM fa_db.market.prices_dedup;

SELECT ticker, COUNT_IF(close_raw IS NULL AND close IS NOT NULL) AS gaps_filled
FROM fa_db.market.prices_ff GROUP BY ticker ORDER BY ticker;

-- B4. Align stocks + NSEI to common trading dates (XRP trades 7 days/week, so kept on its own calendar)
CREATE OR REPLACE TABLE fa_db.market.prices_clean AS
SELECT * FROM fa_db.market.prices_ff
WHERE close IS NOT NULL AND (
      ticker = 'XRP_USD'
   OR trade_date IN (SELECT trade_date FROM fa_db.market.prices_ff
                     WHERE ticker <> 'XRP_USD' AND close IS NOT NULL
                     GROUP BY trade_date HAVING COUNT(DISTINCT ticker) = 6));

-- B5. Rows AFTER cleaning
SELECT ticker, COUNT(*) AS rows_clean FROM fa_db.market.prices_clean GROUP BY ticker ORDER BY ticker;

-- B6. Daily log returns view (everything below reads this)
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker, trade_date, close,
       LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret
FROM fa_db.market.prices_clean;

-- ---------- PART C: descriptive statistics (5 stocks) ----------
-- Snowflake KURTOSIS is, I believe, EXCESS kurtosis (normal = 0). Verify in Snowflake docs.
SELECT ticker,
       AVG(log_ret)      AS mean_ret,
       MEDIAN(log_ret)   AS median_ret,
       STDDEV(log_ret)   AS volatility,
       SKEW(log_ret)     AS skewness,
       KURTOSIS(log_ret) AS excess_kurtosis,
       COUNT(*)          AS n_obs
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY ticker ORDER BY excess_kurtosis DESC;

-- ---------- PART D: correlation ----------
-- Long format (all 25 cells) -> use for the heatmap
SELECT a.ticker AS stock_1, b.ticker AS stock_2, ROUND(CORR(a.log_ret, b.log_ret), 3) AS correlation
FROM fa_db.market.returns a JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.log_ret IS NOT NULL AND b.log_ret IS NOT NULL
  AND a.ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
  AND b.ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY a.ticker, b.ticker ORDER BY stock_1, stock_2;

-- Base-100 series (chart is drawn in the Python script)
CREATE OR REPLACE VIEW fa_db.market.v_norm100 AS
SELECT ticker, trade_date,
       100 * close / FIRST_VALUE(close) OVER (PARTITION BY ticker ORDER BY trade_date) AS idx100
FROM fa_db.market.prices_clean;

-- ---------- PART E: risk ----------
-- E0. Run the Python script first; it prints the highest-weight stock (max-Sharpe portfolio).
SET top_stock = 'BHARTIARTL';     -- <-- REPLACE with the stock Python printed
SET position = 1000000;

-- E1. Historical-simulation VaR, 95% (1-day and 10-day)  +  Parametric (normal) VaR
--     z(95%) = 1.645
SELECT ticker,
  -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret)                          AS hs_var_1d_pct,
  -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret) * $position              AS hs_var_1d_inr,
  -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret) * $position * SQRT(10)   AS hs_var_10d_inr,
  (1.645 * STDDEV(log_ret) - AVG(log_ret))                                        AS param_var_1d_pct,
  (1.645 * STDDEV(log_ret) - AVG(log_ret)) * $position                            AS param_var_1d_inr,
  (1.645 * STDDEV(log_ret) - AVG(log_ret)) * $position * SQRT(10)                 AS param_var_10d_inr,
  KURTOSIS(log_ret)                                                               AS excess_kurtosis
FROM fa_db.market.returns
WHERE ticker = $top_stock AND log_ret IS NOT NULL GROUP BY ticker;

-- E2. Credit scenario: PD 4%, LGD 30%, EAD 10 lakh
SELECT 0.04 * 0.30 * 1000000 AS el_base_inr,          -- 12,000
       0.12 * 0.30 * 1000000 AS el_stressed_inr,      -- 36,000 (PD x 3)
       (0.12 * 0.30 * 1000000) / (0.04 * 0.30 * 1000000) AS multiple;

-- ---------- PART F: portfolio inputs ----------
-- F1. Annualised return and volatility (252 trading days)
SELECT ticker, AVG(log_ret) * 252 AS ann_return, STDDEV(log_ret) * SQRT(252) AS ann_vol
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY ticker ORDER BY ticker;

-- F2. Annualised covariance matrix (long format)
SELECT a.ticker AS stock_1, b.ticker AS stock_2, COVAR_SAMP(a.log_ret, b.log_ret) * 252 AS ann_cov
FROM fa_db.market.returns a JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.log_ret IS NOT NULL AND b.log_ret IS NOT NULL
  AND a.ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
  AND b.ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY a.ticker, b.ticker ORDER BY stock_1, stock_2;

-- F3. Beta vs NIFTY 50
SELECT s.ticker, REGR_SLOPE(s.log_ret, m.log_ret) AS beta, REGR_R2(s.log_ret, m.log_ret) AS r_squared
FROM fa_db.market.returns s JOIN fa_db.market.returns m
  ON s.trade_date = m.trade_date AND m.ticker = 'NSEI'
WHERE s.log_ret IS NOT NULL AND m.log_ret IS NOT NULL
  AND s.ticker IN ('POWERGRID','CIPLA','UPL','VEDL','BHARTIARTL')
GROUP BY s.ticker ORDER BY beta DESC;

-- F4. 30-day rolling volatility (change ticker as needed)
SELECT trade_date,
       STDDEV(log_ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) AS roll_vol_30
FROM fa_db.market.returns WHERE ticker = 'POWERGRID' AND log_ret IS NOT NULL ORDER BY trade_date;
-- Min-variance / max-Sharpe weights come from the Python script (random sim + optimiser, cap 45%).

-- ---------- PART G: advanced ----------
-- G1. 3-sigma anomaly days (list)
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, r.trade_date, ROUND(r.log_ret, 4) AS log_ret, ROUND((r.log_ret - x.m) / x.s, 2) AS z_score
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s
ORDER BY r.ticker, r.trade_date;

-- G2. Anomaly count per instrument
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, COUNT(*) AS outlier_days
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s
GROUP BY r.ticker ORDER BY outlier_days DESC;

-- G3. Crypto vs stocks (daily vol; XRP annualises with sqrt(365), stocks with sqrt(252))
SELECT ticker, STDDEV(log_ret) AS daily_vol,
       STDDEV(log_ret) * SQRT(CASE WHEN ticker = 'XRP_USD' THEN 365 ELSE 252 END) AS ann_vol,
       SKEW(log_ret) AS skewness, KURTOSIS(log_ret) AS excess_kurtosis
FROM fa_db.market.returns WHERE log_ret IS NOT NULL
GROUP BY ticker ORDER BY ann_vol DESC;
