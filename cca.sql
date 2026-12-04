-- =====================================================================
-- Financial Analytics CCA | Harshitha G S | USN 1BY23CB023 | R = 23
-- Basket: POWERGRID, CIPLA, UPL, VEDL, BHARTIARTL | Benchmark: NSEI | Crypto: XRP_USD
-- Rf = 6.3% | VaR 95% | horizon h = 10 days | cap 45% | PD 4% | LGD 30% | EAD Rs 10 lakh
-- Run with "Run All". Names are fully qualified.
-- =====================================================================

-- ---------- SETUP ----------
CREATE WAREHOUSE IF NOT EXISTS fa_wh WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE;
CREATE DATABASE IF NOT EXISTS fa_db;
CREATE SCHEMA IF NOT EXISTS fa_db.market;
USE WAREHOUSE fa_wh; USE DATABASE fa_db; USE SCHEMA market;

-- ---------- PART A: rows loaded per instrument ----------
-- NOTE: if trade_date shows as a huge number, use
-- TO_TIMESTAMP_NTZ(trade_date/1000000000)::DATE in place of trade_date everywhere.
SELECT ticker, COUNT(*) AS rows_loaded, MIN(trade_date) AS first_date, MAX(trade_date) AS last_date
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;

-- ---------- PART B: cleaning ----------
-- B1. Audit BEFORE cleaning (screenshot this)
SELECT ticker,
       COUNT(*)                                   AS rows_raw,
       COUNT(*) - COUNT(DISTINCT trade_date)      AS duplicate_rows,
       SUM(IFF(close IS NULL, 1, 0))              AS null_close
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;

-- B2. Clean table: remove duplicates, align the 6 Indian instruments to common dates,
--     forward-fill missing closes (prices only, never returns).
CREATE OR REPLACE TABLE fa_db.market.clean_prices AS
WITH dedup AS (
  SELECT * FROM fa_db.market.all_prices
  QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY trade_date) = 1
),
common_dates AS (            -- dates on which all six Indian instruments traded
  SELECT trade_date FROM dedup
  WHERE ticker <> 'XRP_USD'
  GROUP BY trade_date HAVING COUNT(DISTINCT ticker) = 6
),
aligned AS (
  SELECT d.* FROM dedup d
  WHERE d.ticker = 'XRP_USD'                                   -- crypto keeps its 24x7 calendar
     OR d.trade_date IN (SELECT trade_date FROM common_dates)
)
SELECT ticker, trade_date,
       open, high, low,
       LAST_VALUE(close) IGNORE NULLS OVER (PARTITION BY ticker ORDER BY trade_date
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS close,   -- forward fill
       volume
FROM aligned;

-- B3. Audit AFTER cleaning + gaps filled
SELECT c.ticker, COUNT(*) AS rows_clean,
       SUM(IFF(r.close IS NULL, 1, 0)) AS gaps_filled
FROM fa_db.market.clean_prices c
JOIN (SELECT DISTINCT ticker, trade_date, close FROM fa_db.market.all_prices) r
  ON r.ticker = c.ticker AND r.trade_date = c.trade_date
GROUP BY c.ticker ORDER BY c.ticker;

-- B4. Daily log returns (the first row of each ticker is NULL by construction)
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker, trade_date, close,
       LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret
FROM fa_db.market.clean_prices;

-- ---------- PART C: descriptive statistics (5 stocks) ----------
SELECT ticker,
       AVG(log_ret)                    AS mean_ret,
       MEDIAN(log_ret)                 AS median_ret,
       STDDEV(log_ret)                 AS daily_vol,
       STDDEV(log_ret) * SQRT(252)     AS ann_vol,
       SKEW(log_ret)                   AS skewness,
       KURTOSIS(log_ret)               AS excess_kurtosis     -- Snowflake KURTOSIS = excess
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker NOT IN ('NSEI','XRP_USD')
GROUP BY ticker ORDER BY excess_kurtosis DESC;

-- ---------- PART D: 5x5 correlation matrix ----------
SELECT a.ticker AS stock_1, b.ticker AS stock_2, ROUND(CORR(a.log_ret, b.log_ret), 2) AS correlation
FROM fa_db.market.returns a JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker NOT IN ('NSEI','XRP_USD') AND b.ticker NOT IN ('NSEI','XRP_USD')
GROUP BY a.ticker, b.ticker ORDER BY a.ticker, b.ticker;

-- ---------- PART E: risk analytics (position Rs 10,00,000 in BHARTIARTL) ----------
-- E1. Historical-simulation VaR, 95%, 1-day and 10-day
SELECT 'BHARTIARTL' AS ticker,
       -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret)                      AS hist_var_pct_1d,
       -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret) * 1000000            AS hist_var_inr_1d,
       -PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY log_ret) * 1000000 * SQRT(10) AS hist_var_inr_10d
FROM fa_db.market.returns WHERE ticker = 'BHARTIARTL' AND log_ret IS NOT NULL;

-- E2. Parametric (normal) VaR, 95%: z = 1.6448536
SELECT 'BHARTIARTL' AS ticker,
       AVG(log_ret) AS mu, STDDEV(log_ret) AS sigma,
       (1.6448536 * STDDEV(log_ret) - AVG(log_ret)) * 1000000            AS param_var_inr_1d,
       (1.6448536 * STDDEV(log_ret) - AVG(log_ret)) * 1000000 * SQRT(10) AS param_var_inr_10d
FROM fa_db.market.returns WHERE ticker = 'BHARTIARTL' AND log_ret IS NOT NULL;

-- E3. Credit scenario: EL = PD x LGD x EAD (EAD = Rs 10 lakh), then PD tripled
SELECT 0.04 * 0.30 * 1000000 AS el_base_inr,        -- 12,000
       0.12 * 0.30 * 1000000 AS el_stressed_inr;    -- 36,000

-- ---------- PART F: portfolio analytics ----------
-- F1. Annualised return and volatility per stock (mean log return x 252)
SELECT ticker, AVG(log_ret) * 252 AS ann_return, STDDEV(log_ret) * SQRT(252) AS ann_vol,
       (AVG(log_ret) * 252 - 0.063) / (STDDEV(log_ret) * SQRT(252)) AS sharpe_single
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker NOT IN ('NSEI','XRP_USD')
GROUP BY ticker ORDER BY ticker;

-- F2. Annualised covariance matrix
SELECT a.ticker AS stock_1, b.ticker AS stock_2, COVAR_SAMP(a.log_ret, b.log_ret) * 252 AS ann_cov
FROM fa_db.market.returns a JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker NOT IN ('NSEI','XRP_USD') AND b.ticker NOT IN ('NSEI','XRP_USD')
GROUP BY a.ticker, b.ticker ORDER BY a.ticker, b.ticker;

-- F3. Beta vs NIFTY 50
SELECT s.ticker, REGR_SLOPE(s.log_ret, m.log_ret) AS beta
FROM fa_db.market.returns s JOIN fa_db.market.returns m
  ON s.trade_date = m.trade_date AND m.ticker = 'NSEI'
WHERE s.ticker NOT IN ('NSEI','XRP_USD') GROUP BY s.ticker ORDER BY beta DESC;

-- F4. 30-day rolling volatility (POWERGRID), annualised
SELECT trade_date,
       STDDEV(log_ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) * SQRT(252) AS roll_vol_30
FROM fa_db.market.returns WHERE ticker = 'POWERGRID' AND log_ret IS NOT NULL ORDER BY trade_date;

-- F5. Date of POWERGRID's most extreme returns (explains the rolling-vol spike)
SELECT trade_date, log_ret FROM fa_db.market.returns
WHERE ticker = 'POWERGRID' AND log_ret IS NOT NULL
ORDER BY ABS(log_ret) DESC LIMIT 10;

-- ---------- PART G: advanced ----------
-- G1. 3-sigma outlier days: count per instrument
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, COUNT(*) AS outlier_days
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s
GROUP BY r.ticker ORDER BY r.ticker;

-- G2. The outlier days themselves (stocks only) with z-score
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s
            FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, r.trade_date, ROUND(r.log_ret, 4) AS log_ret, ROUND((r.log_ret - x.m) / x.s, 2) AS z_score
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL AND ABS(r.log_ret - x.m) > 3 * x.s AND r.ticker NOT IN ('NSEI','XRP_USD')
ORDER BY r.ticker, r.trade_date;

-- G3. Crypto vs stocks (XRP trades 365 days/yr, so SQRT(365); SQRT(252) shown for like-for-like)
SELECT ticker, STDDEV(log_ret) AS daily_vol,
       STDDEV(log_ret) * SQRT(IFF(ticker = 'XRP_USD', 365, 252)) AS ann_vol_own_calendar,
       STDDEV(log_ret) * SQRT(252)                               AS ann_vol_sqrt252,
       SKEW(log_ret) AS skewness, KURTOSIS(log_ret) AS excess_kurtosis
FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker ORDER BY ann_vol_sqrt252 DESC;