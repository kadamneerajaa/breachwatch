-- =====================================================================
-- BreachWatch: 04 - Kimball dimensional model (data warehouse layer)
--
-- Business process : public-company disclosure of material cyber incidents
-- Fact tables      : FCT_CYBER_INCIDENT  (accumulating snapshot,
--                                          grain = one row per incident)
--                    FCT_FILING          (transaction fact,
--                                          grain = one row per SEC filing)
-- Dimensions       : DIM_DATE (role-playing), DIM_COMPANY, DIM_FORM_TYPE,
--                    DIM_DISCLOSURE_PROFILE (junk dimension)
--
-- Sources: BREACHWATCH.RAW (as received) and BREACHWATCH.MARTS (cleaned
-- text + LLM extractions). Builds into a new schema BREACHWATCH.DW.
-- Run top to bottom ONCE (Cmd+A, Run). Safe to re-run.
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
CREATE SCHEMA IF NOT EXISTS BREACHWATCH.DW;
USE SCHEMA BREACHWATCH.DW;

-- ---------------------------------------------------------------------
-- 1. DIM_DATE: one row per calendar day, 2023-2026, with US federal
--    holidays so business days are counted correctly.
--    Row -1 is the "unknown date" member (e.g. materiality date not stated).
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE DIM_DATE AS
WITH days AS (
  SELECT DATEADD('day', ROW_NUMBER() OVER (ORDER BY SEQ4()) - 1, '2023-01-01'::DATE) AS calendar_date
  FROM TABLE(GENERATOR(ROWCOUNT => 1461))          -- 2023-01-01 .. 2026-12-31
),
holidays AS (
  SELECT column1::DATE AS holiday_date, column2::STRING AS holiday_name
  FROM VALUES
    ('2023-01-02','New Year''s Day (observed)'), ('2023-01-16','Martin Luther King Jr. Day'),
    ('2023-02-20','Washington''s Birthday'),     ('2023-05-29','Memorial Day'),
    ('2023-06-19','Juneteenth'),                 ('2023-07-04','Independence Day'),
    ('2023-09-04','Labor Day'),                  ('2023-10-09','Columbus Day'),
    ('2023-11-10','Veterans Day (observed)'),    ('2023-11-23','Thanksgiving Day'),
    ('2023-12-25','Christmas Day'),
    ('2024-01-01','New Year''s Day'),            ('2024-01-15','Martin Luther King Jr. Day'),
    ('2024-02-19','Washington''s Birthday'),     ('2024-05-27','Memorial Day'),
    ('2024-06-19','Juneteenth'),                 ('2024-07-04','Independence Day'),
    ('2024-09-02','Labor Day'),                  ('2024-10-14','Columbus Day'),
    ('2024-11-11','Veterans Day'),               ('2024-11-28','Thanksgiving Day'),
    ('2024-12-25','Christmas Day'),
    ('2025-01-01','New Year''s Day'),            ('2025-01-20','Martin Luther King Jr. Day'),
    ('2025-02-17','Washington''s Birthday'),     ('2025-05-26','Memorial Day'),
    ('2025-06-19','Juneteenth'),                 ('2025-07-04','Independence Day'),
    ('2025-09-01','Labor Day'),                  ('2025-10-13','Columbus Day'),
    ('2025-11-11','Veterans Day'),               ('2025-11-27','Thanksgiving Day'),
    ('2025-12-25','Christmas Day'),
    ('2026-01-01','New Year''s Day'),            ('2026-01-19','Martin Luther King Jr. Day'),
    ('2026-02-16','Washington''s Birthday'),     ('2026-05-25','Memorial Day'),
    ('2026-06-19','Juneteenth'),                 ('2026-07-03','Independence Day (observed)'),
    ('2026-09-07','Labor Day'),                  ('2026-10-12','Columbus Day'),
    ('2026-11-11','Veterans Day'),               ('2026-11-26','Thanksgiving Day'),
    ('2026-12-25','Christmas Day')
)
SELECT
  TO_NUMBER(TO_CHAR(d.calendar_date, 'YYYYMMDD'))           AS date_key,
  d.calendar_date,
  YEAR(d.calendar_date)                                     AS year,
  QUARTER(d.calendar_date)                                  AS quarter,
  MONTH(d.calendar_date)                                    AS month,
  MONTHNAME(d.calendar_date)                                AS month_name,
  DAY(d.calendar_date)                                      AS day_of_month,
  DAYNAME(d.calendar_date)                                  AS day_name,
  DAYOFWEEKISO(d.calendar_date) >= 6                        AS is_weekend,
  h.holiday_name IS NOT NULL                                AS is_federal_holiday,
  h.holiday_name,
  (DAYOFWEEKISO(d.calendar_date) <= 5 AND h.holiday_name IS NULL) AS is_business_day
FROM days d
LEFT JOIN holidays h ON h.holiday_date = d.calendar_date
UNION ALL
SELECT -1, NULL, NULL, NULL, NULL, 'Unknown', NULL, 'Unknown', NULL, NULL, NULL, NULL;


-- ---------------------------------------------------------------------
-- 2. DIM_COMPANY: one row per company (SEC CIK is the natural key).
--    SCD Type 1 for now: name/ticker changes overwrite.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE DIM_COMPANY AS
SELECT
  ROW_NUMBER() OVER (ORDER BY ticker) AS company_key,
  cik, ticker, company_name
FROM (
  SELECT record:cik::NUMBER                    AS cik,
         ANY_VALUE(record:ticker::STRING)       AS ticker,
         ANY_VALUE(record:company_name::STRING) AS company_name
  FROM BREACHWATCH.RAW.FILINGS_METADATA
  GROUP BY record:cik::NUMBER
);


-- ---------------------------------------------------------------------
-- 3. DIM_FORM_TYPE: small static dimension
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE DIM_FORM_TYPE AS
SELECT column1::NUMBER AS form_type_key, column2::STRING AS form_type,
       column3::STRING AS form_description, column4::STRING AS filing_role
FROM VALUES
  (1, '8-K',   'Current report: first disclosure of the incident', 'Original'),
  (2, '8-K/A', 'Amendment: update to an earlier 8-K',                'Amendment');


-- ---------------------------------------------------------------------
-- 4. DIM_DISCLOSURE_PROFILE: junk dimension that combines two low-
--    cardinality flags instead of storing text in the fact table.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE DIM_DISCLOSURE_PROFILE AS
SELECT
  ROW_NUMBER() OVER (ORDER BY s.date_source, t.timeliness_status) AS disclosure_profile_key,
  s.date_source,
  s.date_source = 'Stated in filing'                             AS materiality_date_stated,
  t.timeliness_status
FROM (SELECT column1::STRING AS date_source FROM VALUES ('Stated in filing'), ('Fallback: report date')) s
CROSS JOIN (SELECT column1::STRING AS timeliness_status
            FROM VALUES ('On time'), ('Late'), ('Check: date after filing'), ('Original 8-K not in data')) t;


-- ---------------------------------------------------------------------
-- 5. FCT_CYBER_INCIDENT: accumulating snapshot fact
--    Grain: one row per cyber incident (an original 8-K plus its 8-K/As).
--    Filings of the same company with the same cover-page report date
--    are treated as one incident chain.
--    Milestone dates (discovery, materiality, report, first and last
--    filing) are role-playing foreign keys to DIM_DATE.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FCT_CYBER_INCIDENT AS
WITH filings AS (
  SELECT f.accession_number, f.form_type, f.filing_date, f.report_date,
         m.record:cik::NUMBER AS cik,
         TRY_PARSE_JSON(REGEXP_SUBSTR(e.llm_raw, '\\{.*\\}', 1, 1, 's')) AS j
  FROM BREACHWATCH.MARTS.FILINGS f
  JOIN BREACHWATCH.RAW.FILINGS_METADATA m
    ON m.record:accession_number::STRING = f.accession_number
  JOIN BREACHWATCH.MARTS.INCIDENT_DATE_EXTRACTIONS e
    ON e.accession_number = f.accession_number
),
incidents AS (
  SELECT cik, report_date,
         MIN(filing_date)                                   AS first_filing_date,
         MAX(filing_date)                                   AS last_filing_date,
         COUNT(*)                                           AS filing_count,
         COUNT_IF(form_type = '8-K/A')                      AS amendment_count,
         MAX(IFF(form_type = '8-K', accession_number, NULL)) AS original_accession_number
  FROM filings
  GROUP BY cik, report_date
),
lead_filing AS (   -- dates come from the original 8-K, or the earliest filing if no original
  SELECT cik, report_date,
         TRY_TO_DATE(j:discovery_date::STRING)   AS discovery_date,
         TRY_TO_DATE(j:materiality_date::STRING) AS materiality_date,
         j:evidence::STRING                      AS evidence
  FROM filings
  QUALIFY ROW_NUMBER() OVER (PARTITION BY cik, report_date
                             ORDER BY IFF(form_type = '8-K', 0, 1), filing_date) = 1
),
base AS (
  SELECT i.*, l.discovery_date, l.materiality_date, l.evidence,
         COALESCE(l.materiality_date, i.report_date) AS clock_start,
         IFF(l.materiality_date IS NOT NULL, 'Stated in filing', 'Fallback: report date') AS date_source
  FROM incidents i
  JOIN lead_filing l ON l.cik = i.cik AND EQUAL_NULL(l.report_date, i.report_date)
),
measured AS (      -- business days counted through DIM_DATE (weekends AND holidays skipped)
  SELECT b.cik, b.report_date,
         COUNT_IF(dd.is_business_day) AS business_days
  FROM base b
  LEFT JOIN DIM_DATE dd
    ON dd.calendar_date >  b.clock_start
   AND dd.calendar_date <= b.first_filing_date
  GROUP BY b.cik, b.report_date
),
final AS (
  SELECT b.*,
         IFF(b.clock_start > b.first_filing_date, NULL, m.business_days) AS business_days_to_file,
         CASE
           WHEN b.original_accession_number IS NULL THEN 'Original 8-K not in data'
           WHEN b.clock_start > b.first_filing_date THEN 'Check: date after filing'
           WHEN m.business_days <= 4                THEN 'On time'
           ELSE 'Late'
         END AS timeliness_status
  FROM base b
  JOIN measured m ON m.cik = b.cik AND EQUAL_NULL(m.report_date, b.report_date)
)
SELECT
  ROW_NUMBER() OVER (ORDER BY f.first_filing_date, f.cik)                AS incident_key,
  c.company_key,
  COALESCE(TO_NUMBER(TO_CHAR(f.discovery_date,    'YYYYMMDD')), -1)      AS discovery_date_key,
  COALESCE(TO_NUMBER(TO_CHAR(f.materiality_date,  'YYYYMMDD')), -1)      AS materiality_date_key,
  COALESCE(TO_NUMBER(TO_CHAR(f.report_date,       'YYYYMMDD')), -1)      AS report_date_key,
  TO_NUMBER(TO_CHAR(f.first_filing_date, 'YYYYMMDD'))                    AS first_filing_date_key,
  TO_NUMBER(TO_CHAR(f.last_filing_date,  'YYYYMMDD'))                    AS last_filing_date_key,
  p.disclosure_profile_key,
  f.original_accession_number,                                -- degenerate dimension
  f.filing_count,
  f.amendment_count,
  f.business_days_to_file,
  DATEDIFF('day', f.discovery_date, f.first_filing_date)                 AS days_discovery_to_filing,
  DATEDIFF('day', f.first_filing_date, f.last_filing_date)               AS days_first_to_last_filing,
  IFF(f.materiality_date IS NOT NULL, 1, 0)                              AS materiality_date_stated_flag,
  f.evidence                                                             AS materiality_evidence
FROM final f
JOIN DIM_COMPANY c            ON c.cik = f.cik
JOIN DIM_DISCLOSURE_PROFILE p ON p.date_source = f.date_source
                             AND p.timeliness_status = f.timeliness_status;


-- ---------------------------------------------------------------------
-- 6. FCT_FILING: transaction fact
--    Grain: one row per SEC filing (original or amendment).
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FCT_FILING AS
WITH chunk_counts AS (
  SELECT accession_number, COUNT(*) AS chunk_count
  FROM BREACHWATCH.MARTS.FILING_CHUNKS
  GROUP BY accession_number
)
SELECT
  f.accession_number,                                         -- degenerate dimension
  c.company_key,
  ft.form_type_key,
  TO_NUMBER(TO_CHAR(f.filing_date, 'YYYYMMDD'))                         AS filing_date_key,
  COALESCE(TO_NUMBER(TO_CHAR(f.report_date, 'YYYYMMDD')), -1)           AS report_date_key,
  i.incident_key,
  1                                                                      AS filing_count,
  LENGTH(f.section_text)                                                 AS item_105_chars,
  COALESCE(cc.chunk_count, 0)                                            AS chunk_count
FROM BREACHWATCH.MARTS.FILINGS f
JOIN BREACHWATCH.RAW.FILINGS_METADATA m ON m.record:accession_number::STRING = f.accession_number
JOIN DIM_COMPANY c    ON c.cik = m.record:cik::NUMBER
JOIN DIM_FORM_TYPE ft ON ft.form_type = f.form_type
LEFT JOIN chunk_counts cc ON cc.accession_number = f.accession_number
LEFT JOIN FCT_CYBER_INCIDENT i
       ON i.company_key = c.company_key
      AND i.report_date_key = COALESCE(TO_NUMBER(TO_CHAR(f.report_date, 'YYYYMMDD')), -1);


-- =====================================================================
-- CHECKS (run after the build)
-- =====================================================================
-- Row counts: expect 1462 dates, 20 companies, 44 filings, about 20 incidents.
-- More incidents than companies means an amendment's report date differs from
-- its original's; those show up as 'Original 8-K not in data' (a data-quality signal).
SELECT 'DIM_DATE' AS table_name, COUNT(*) AS row_count FROM DIM_DATE
UNION ALL SELECT 'DIM_COMPANY', COUNT(*) FROM DIM_COMPANY
UNION ALL SELECT 'DIM_FORM_TYPE', COUNT(*) FROM DIM_FORM_TYPE
UNION ALL SELECT 'DIM_DISCLOSURE_PROFILE', COUNT(*) FROM DIM_DISCLOSURE_PROFILE
UNION ALL SELECT 'FCT_CYBER_INCIDENT', COUNT(*) FROM FCT_CYBER_INCIDENT
UNION ALL SELECT 'FCT_FILING', COUNT(*) FROM FCT_FILING;

-- Every filing belongs to an incident (expect 0)
SELECT COUNT(*) AS filings_without_incident FROM FCT_FILING WHERE incident_key IS NULL;


-- =====================================================================
-- DEMO QUERIES (star joins)
-- =====================================================================
-- D1. Incidents with company and every milestone date (role-playing DIM_DATE)
SELECT c.ticker, c.company_name,
       disc.calendar_date AS discovered,
       mat.calendar_date  AS materiality_decided,
       rep.calendar_date  AS report_date,
       fst.calendar_date  AS first_filed,
       f.amendment_count,
       f.business_days_to_file,
       f.days_discovery_to_filing,
       p.date_source,
       p.timeliness_status
FROM FCT_CYBER_INCIDENT f
JOIN DIM_COMPANY c            ON c.company_key = f.company_key
JOIN DIM_DATE disc            ON disc.date_key = f.discovery_date_key
JOIN DIM_DATE mat             ON mat.date_key  = f.materiality_date_key
JOIN DIM_DATE rep             ON rep.date_key  = f.report_date_key
JOIN DIM_DATE fst             ON fst.date_key  = f.first_filing_date_key
JOIN DIM_DISCLOSURE_PROFILE p ON p.disclosure_profile_key = f.disclosure_profile_key
ORDER BY f.days_discovery_to_filing DESC NULLS LAST;

-- D2. How often is the materiality date actually stated?
SELECT p.date_source, p.timeliness_status, COUNT(*) AS incidents
FROM FCT_CYBER_INCIDENT f
JOIN DIM_DISCLOSURE_PROFILE p ON p.disclosure_profile_key = f.disclosure_profile_key
GROUP BY p.date_source, p.timeliness_status
ORDER BY incidents DESC;

-- D3. Filing activity by quarter and form type
SELECT d.year, d.quarter, ft.form_type, SUM(f.filing_count) AS filings
FROM FCT_FILING f
JOIN DIM_DATE d       ON d.date_key = f.filing_date_key
JOIN DIM_FORM_TYPE ft ON ft.form_type_key = f.form_type_key
GROUP BY d.year, d.quarter, ft.form_type
ORDER BY d.year, d.quarter, ft.form_type;

-- D4. Which incidents had the longest disclosure chains?
SELECT c.ticker, f.filing_count, f.amendment_count, f.days_first_to_last_filing
FROM FCT_CYBER_INCIDENT f
JOIN DIM_COMPANY c ON c.company_key = f.company_key
ORDER BY f.amendment_count DESC, f.days_first_to_last_filing DESC;
