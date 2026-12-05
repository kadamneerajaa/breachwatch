-- =====================================================================
-- BreachWatch: 09 - App views over the synthetic test layer
--
-- V_SUMMARY : the main results, one row per metric, ready to display
-- V_SAMPLES : one row per synthetic company, truth vs AI side by side
-- V_INCIDENTS: one row per synthetic company, measured exactly like the real
--              incidents (pipeline-extracted dates only, never the truth)
--
-- Views only: they read the tables built by 08_synthetic.sql and change
-- nothing. They always show the LATEST run of 08 (currently 1,000
-- companies), except run time and warehouse credits, which are not stored
-- in any table and are typed in below from results/out_08_n1000.txt.
-- Needs 08_synthetic.sql to have run first. Safe to re-run.
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
USE SCHEMA BREACHWATCH.SYNTHETIC;

CREATE OR REPLACE VIEW V_SAMPLES AS
SELECT t.ticker,
       t.company_name,
       f.section_text                                              AS filing_text,
       t.discovery_date                                            AS true_discovery,
       e.extracted_discovery_date                                  AS ai_discovery,
       IFF(t.states_materiality_date, t.materiality_date, NULL)    AS true_materiality,
       e.extracted_materiality_date                                AS ai_materiality,
       t.files_late                                                AS true_late,
       tl.measured_status = 'Late'                                 AS predicted_late,
       COALESCE(e.extracted_discovery_date = t.discovery_date, FALSE)
         AND EQUAL_NULL(e.extracted_materiality_date,
                        IFF(t.states_materiality_date, t.materiality_date, NULL))
         AND (tl.measured_status = 'Late') = t.files_late           AS all_correct,
       TRUE                                                        AS is_synthetic
FROM SYN_TRUTH t
JOIN SYN_FILINGS f     USING (ticker)
JOIN SYN_EXTRACTIONS e USING (ticker)
JOIN SYN_TIMELINESS tl USING (ticker);

CREATE OR REPLACE VIEW V_SUMMARY AS
WITH s AS (
  SELECT
    COUNT(*)                                                         AS n,
    COUNT_IF(ai_discovery = true_discovery)                          AS disc_ok,
    COUNT_IF(ai_materiality IS NOT NULL AND true_materiality IS NOT NULL) AS tp,
    COUNT_IF(ai_materiality IS NOT NULL AND true_materiality IS NULL)     AS fp,
    COUNT_IF(ai_materiality IS NULL AND true_materiality IS NOT NULL)     AS fn,
    COUNT_IF(true_materiality IS NULL)                               AS not_stated,
    COUNT_IF(ai_materiality IS NOT NULL AND true_materiality IS NULL
             AND ai_materiality = true_discovery)                    AS fp_is_discovery,
    COUNT_IF(true_late)                                              AS late,
    COUNT_IF(true_late AND predicted_late)                           AS late_caught,
    COUNT_IF(NOT true_late)                                          AS on_time,
    COUNT_IF(NOT true_late AND predicted_late)                       AS false_alarm
  FROM V_SAMPLES
),
fb AS (
  SELECT COUNT(*) AS false_alarm_fallback
  FROM SYN_TIMELINESS tl JOIN SYN_TRUTH t USING (ticker)
  WHERE NOT t.files_late AND tl.measured_status = 'Late' AND tl.date_source = 'Fallback: report date'
),
r AS (SELECT * FROM SYN_RETRIEVAL_SCORE),
c AS (SELECT SUM(ai_credits) AS ai_credits FROM SYN_COST)
SELECT section, metric, value, detail, sort_order, TRUE AS is_synthetic
FROM (
  SELECT 'Date extraction' AS section, 'Discovery date accuracy' AS metric,
         ROUND(100 * disc_ok / n) || '%' AS value,
         'AI date matches the true discovery date in ' || disc_ok || ' of ' || n || ' filings' AS detail,
         1 AS sort_order
  FROM s
  UNION ALL
  SELECT 'Date extraction', 'Materiality detection: precision',
         ROUND(100 * tp / NULLIF(tp + fp, 0)) || '%',
         'When the AI finds a materiality date, the filing really states one (' || tp || ' of ' || (tp + fp) || ')',
         2
  FROM s
  UNION ALL
  SELECT 'Date extraction', 'Materiality detection: recall',
         ROUND(100 * tp / NULLIF(tp + fn, 0)) || '%',
         'Filings that state a materiality date where the AI found it (' || tp || ' of ' || (tp + fn) || ')',
         3
  FROM s
  UNION ALL
  SELECT 'Date extraction', 'Invented materiality dates',
         fp::STRING,
         'Out of ' || not_stated || ' filings that give no materiality date; '
           || fp_is_discovery || ' of ' || fp || ' were the discovery date mistaken for it',
         4
  FROM s
  UNION ALL
  SELECT 'Deadline check', 'Late filers caught',
         ROUND(100 * late_caught / NULLIF(late, 0)) || '%',
         late_caught || ' of ' || late || ' companies that filed after 4 business days were flagged late',
         5
  FROM s
  UNION ALL
  SELECT 'Deadline check', 'On-time filers flagged late',
         ROUND(100 * false_alarm / NULLIF(on_time, 0)) || '%',
         false_alarm || ' of ' || on_time || ' on-time filers; ' || fb.false_alarm_fallback
           || ' because the filing gives no materiality date and the cover-page date is earlier',
         6
  FROM s, fb
  UNION ALL
  SELECT 'Search at scale', 'Hit rate (top 5)',
         hit_rate_top5_pct || '%',
         'Right company in the top 5 for ' || hits_top5 || ' of ' || questions || ' questions, searching '
           || real_chunks || ' real + ' || synthetic_chunks || ' synthetic pieces',
         7
  FROM r
  UNION ALL
  SELECT 'Search at scale', 'MRR',
         TO_CHAR(mrr, 'FM0.00'),
         'How high the right company ranks on average (1.00 = always first)',
         8
  FROM r
  UNION ALL
  SELECT 'Cost', 'Run time',
         '8 min 51 s',
         'All 8 steps of 08_synthetic.sql at 1,000 companies on an X-Small warehouse (results/out_08_n1000.txt)',
         9
  UNION ALL
  SELECT 'Cost', 'AI credits',
         TO_CHAR(ai_credits, 'FM0.00'),
         'Tokens used x this account''s rates (llama3.3-70b 0.432, arctic-embed-m 0.03 credits per million tokens)',
         10
  FROM c
  UNION ALL
  SELECT 'Cost', 'Total credits',
         '≈ ' || TO_CHAR(ai_credits + 0.15, 'FM0.0') || '–' || TO_CHAR(ai_credits + 0.23, 'FM0.0'),
         'AI credits plus an estimated 0.15–0.23 warehouse credits for 531 s of X-Small time',
         11
  FROM c
);

-- V_INCIDENTS: the same timeline columns as the real incidents in DW, built ONLY
--   from what the pipeline sees: AI-extracted dates (SYN_EXTRACTIONS) and the
--   filing's own record (SYN_FILINGS: cover-page report date, filing date).
--   Deadline start = extracted materiality date if stated, otherwise the
--   cover-page date; business days counted after that day up to and including
--   the filing date with DW.DIM_DATE (weekends and federal holidays skipped),
--   the same rule as FCT_CYBER_INCIDENT in sql/04.
CREATE OR REPLACE VIEW V_INCIDENTS AS
WITH b AS (
  SELECT f.ticker,
         f.company_name                                              AS company,
         e.extracted_discovery_date                                  AS discovered,
         e.extracted_materiality_date                                AS materiality_decided,
         f.report_date,
         f.filing_date                                               AS first_filed,
         COALESCE(e.extracted_materiality_date, f.report_date)       AS clock_start,
         IFF(e.extracted_materiality_date IS NOT NULL,
             'Stated in filing', 'Cover-page date')                  AS date_source
  FROM SYN_FILINGS f
  JOIN SYN_EXTRACTIONS e USING (ticker)
),
m AS (
  SELECT b.ticker, COUNT_IF(dd.is_business_day) AS business_days
  FROM b
  LEFT JOIN BREACHWATCH.DW.DIM_DATE dd
    ON dd.calendar_date >  b.clock_start
   AND dd.calendar_date <= b.first_filed
  GROUP BY b.ticker
)
SELECT b.ticker, b.company, b.discovered, b.materiality_decided, b.report_date, b.first_filed,
       IFF(b.clock_start > b.first_filed, NULL, m.business_days)    AS business_days_to_file,
       DATEDIFF('day', b.discovered, b.first_filed)                 AS days_discovery_to_filing,
       b.date_source,
       CASE
         WHEN b.clock_start > b.first_filed THEN 'Check: date after filing'   -- same guard as sql/04; does not occur today
         WHEN m.business_days <= 4          THEN 'Within 4 business days'
         ELSE 'Filed after 4 business days'
       END                                                          AS status,
       TRUE                                                         AS is_synthetic
FROM b JOIN m USING (ticker);

-- Show: the summary, and a few sample rows (some right, some wrong)
SELECT * EXCLUDE is_synthetic FROM V_INCIDENTS ORDER BY ticker LIMIT 5;

SELECT status, date_source, COUNT(*) AS companies FROM V_INCIDENTS GROUP BY ALL ORDER BY status, date_source;

SELECT section, metric, value, detail FROM V_SUMMARY ORDER BY sort_order;

SELECT * EXCLUDE (filing_text, is_synthetic) FROM (
  (SELECT * FROM V_SAMPLES WHERE all_correct ORDER BY ticker LIMIT 3)
  UNION ALL
  (SELECT * FROM V_SAMPLES WHERE NOT all_correct ORDER BY ticker LIMIT 3)
) ORDER BY ticker;
