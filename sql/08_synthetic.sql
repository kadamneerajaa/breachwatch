-- =====================================================================
-- BreachWatch: 08 - Synthetic test layer
--
-- Purpose: test the pipeline against KNOWN answers. We invent fictional
-- companies with known incident facts, let the model write an Item 1.05
-- section from those facts, then run the same date extraction (03), the
-- same 4-business-day check (04), and the same v2 chunking + labelling
-- (06) with the query instruction (07), and score everything against
-- the truth.
--
-- Rules followed here:
--   * Everything lives in BREACHWATCH.SYNTHETIC. RAW, MARTS and DW are
--     only READ (DW.DIM_DATE for business days, MARTS.FILING_CHUNKS_V2
--     as the real half of the search corpus). Nothing in them is changed.
--   * Every row carries is_synthetic = TRUE.
--   * Company names are invented from made-up syllables; tickers are SYN####.
--   * These numbers measure the PIPELINE, not real companies: no finding
--     about real filers comes from this script.
--
-- Size: change n_companies below (max 5000). AI calls are set-based (one
-- statement per stage over all companies, batched by Snowflake), never
-- one query per company.
-- Steps are marked "-- @@STEP n" so they can be run one at a time.
-- Safe to re-run: every table here is rebuilt from SYN_TRUTH.
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
CREATE SCHEMA IF NOT EXISTS BREACHWATCH.SYNTHETIC;
USE SCHEMA BREACHWATCH.SYNTHETIC;
SET n_companies = 1000;

-- @@STEP 1: SYN_TRUTH - fictional companies and their known facts
--   Facts come from deterministic hashes, so the same n gives the same
--   companies every run. Industry / attack / system / city use list sizes
--   7, 8, 9 and 11 (pairwise coprime), so every company has a UNIQUE
--   combination of the four facts (up to 5,544 companies).
--   Filing date = the k-th business day after the materiality date, using
--   DW.DIM_DATE (weekends and US federal holidays skipped):
--   k = 1-4 when on time, 5-15 when late (exactly 15% late, 30% state the
--   materiality date; which companies is decided by a hash ranking).
--   Cover-page report date = materiality date (70%) or discovery date (30%).
CREATE OR REPLACE TABLE SYN_TRUTH AS
WITH lists AS (
  SELECT
    ARRAY_CONSTRUCT('Zor','Quel','Tav','Brin','Vex','Mor','Kest','Ulv','Dra','Fen')          AS s1,
    ARRAY_CONSTRUCT('an','el','ix','or','um','ath','iv','eon','ul','ar')                    AS s2,
    ARRAY_CONSTRUCT('vane','dris','mont','quell','tor','wyn','rask','thal','bryn','dex')    AS s3,
    ARRAY_CONSTRUCT('Logistics, Inc.','Health Services, Inc.','Foods Corp.','Industries, Inc.',
                    'Financial Corp.','Power & Light Co.','Retail Group, Inc.')             AS name_suffix,
    ARRAY_CONSTRUCT('freight logistics','health care services','packaged foods','industrial manufacturing',
                    'consumer lending','electric utility','specialty retail')               AS industry,
    ARRAY_CONSTRUCT('a ransomware attack','a business email compromise',
                    'the compromise of a third-party software vendor',
                    'theft of customer data by an unauthorized actor',
                    'a credential-stuffing attack on customer accounts',
                    'malware on plant control systems',
                    'an intrusion into its cloud hosting environment',
                    'unauthorized access by a former contractor')                           AS attack,
    ARRAY_CONSTRUCT('order management system','payroll platform','customer web portal',
                    'warehouse management system','billing system','corporate email servers',
                    'point-of-sale network','scheduling system','fleet telematics platform') AS affected_system,
    ARRAY_CONSTRUCT('Tulsa, Oklahoma','Boise, Idaho','Dayton, Ohio','Spokane, Washington',
                    'Savannah, Georgia','Fresno, California','Lexington, Kentucky','Duluth, Minnesota',
                    'Albuquerque, New Mexico','Wichita, Kansas','Burlington, Vermont')      AS city
),
ids AS (
  SELECT ROW_NUMBER() OVER (ORDER BY SEQ4()) AS i
  FROM TABLE(GENERATOR(ROWCOUNT => 5000))
  QUALIFY i <= $n_companies
),
facts AS (
  SELECT
    i,
    'SYN' || LPAD(i::STRING, 4, '0') AS ticker,
    l.s1[MOD(i, 10)]::STRING || l.s2[MOD(FLOOR(i / 10), 10)]::STRING || l.s3[MOD(FLOOR(i / 100), 10)]::STRING
      || ' ' || l.name_suffix[MOD(i, 7)]::STRING                        AS company_name,
    l.industry[MOD(i, 7)]::STRING                                         AS industry,
    l.attack[MOD(i, 8)]::STRING                                           AS attack_type,
    l.affected_system[MOD(i, 9)]::STRING                                  AS affected_system,
    l.city[MOD(i, 11)]::STRING                                            AS location,
    DATEADD('day', MOD(ABS(HASH(i, 'discovery')), 1000), '2024-01-02'::DATE) AS discovery_date,
    MOD(ABS(HASH(i, 'materiality')), 19) + 2                              AS days_to_materiality,
    -- exactly 30% state the date and 15% file late: the companies ranked first by a hash
    ROW_NUMBER() OVER (ORDER BY HASH(i, 'stated')) <= ROUND(0.30 * $n_companies) AS states_materiality_date,
    ROW_NUMBER() OVER (ORDER BY HASH(i, 'late'))   <= ROUND(0.15 * $n_companies) AS files_late,
    MOD(ABS(HASH(i, 'report')), 100) < 70                                 AS report_date_is_materiality,
    MOD(ABS(HASH(i, 'bdays')), 100)                                       AS bd_seed
  FROM ids CROSS JOIN lists l
),
dated AS (
  SELECT f.*,
         DATEADD('day', days_to_materiality, discovery_date)              AS materiality_date,
         IFF(files_late, 5 + MOD(bd_seed, 11), 1 + MOD(bd_seed, 4))       AS true_business_days
  FROM facts f
),
filed AS (
  SELECT d.*, dd.calendar_date AS filing_date
  FROM dated d
  JOIN BREACHWATCH.DW.DIM_DATE dd
    ON dd.is_business_day
   AND dd.calendar_date >  d.materiality_date
   AND dd.calendar_date <= DATEADD('day', 40, d.materiality_date)
  QUALIFY ROW_NUMBER() OVER (PARTITION BY d.i ORDER BY dd.calendar_date) = d.true_business_days
)
SELECT i AS company_no, ticker, company_name, industry, attack_type, affected_system, location,
       discovery_date, materiality_date,
       IFF(report_date_is_materiality, materiality_date, discovery_date) AS report_date,
       filing_date, true_business_days, states_materiality_date, files_late,
       'SYN-' || ticker || '-8K' AS accession_number,
       TRUE AS is_synthetic
FROM filed;

-- Check: n companies, unique names/tickers/fact combinations, ~30% stated, ~15% late
SELECT $n_companies                                             AS requested,
       COUNT(*)                                                 AS companies,
       COUNT(DISTINCT company_name)                             AS distinct_names,
       COUNT(DISTINCT ticker)                                   AS distinct_tickers,
       COUNT(DISTINCT industry || attack_type || affected_system || location) AS distinct_fact_sets,
       ROUND(AVG(IFF(states_materiality_date, 1, 0)) * 100)     AS pct_stated,
       ROUND(AVG(IFF(files_late, 1, 0)) * 100)                  AS pct_late,
       COUNT_IF(files_late <> (true_business_days > 4))         AS late_flag_inconsistent,
       MIN(discovery_date)                                      AS first_discovery,
       MAX(filing_date)                                         AS last_filing,
       COUNT_IF(NOT is_synthetic)                               AS not_marked_synthetic
FROM SYN_TRUTH;

-- Check: no overlap with the real filers' tickers or names (expect 0)
SELECT COUNT(*) AS overlaps_with_real
FROM SYN_TRUTH s
JOIN BREACHWATCH.RAW.FILINGS_METADATA m
  ON UPPER(m.record:ticker::STRING) = s.ticker
  OR UPPER(m.record:company_name::STRING) = UPPER(s.company_name);

SELECT ticker, company_name, attack_type, affected_system, location, discovery_date,
       materiality_date, report_date, filing_date, true_business_days,
       states_materiality_date, files_late
FROM SYN_TRUTH ORDER BY company_no LIMIT 5;


-- @@STEP 2: SYN_FILINGS - the model writes an Item 1.05 section from each company's facts
CREATE OR REPLACE TABLE SYN_FILINGS AS
WITH p AS (
  SELECT t.*,
         TO_CHAR(discovery_date, 'MMMM') || ' ' || DAY(discovery_date) || ', ' || YEAR(discovery_date)       AS discovery_text,
         TO_CHAR(materiality_date, 'MMMM') || ' ' || DAY(materiality_date) || ', ' || YEAR(materiality_date) AS materiality_text
  FROM SYN_TRUTH t
),
prompts AS (
  SELECT p.*, CONCAT(
    'You are drafting Item 1.05 (Material Cybersecurity Incidents) of a Form 8-K for a FICTIONAL company. ',
    'The text is synthetic test data. Write it in the formal style of a real SEC filing. ',
    'Output only the section text: no cover page, no commentary, no markdown. ',
    'Line 1 must be exactly: Item 1.05 Material Cybersecurity Incidents. ',
    'Then write 3 to 5 paragraphs, separated by blank lines. ',
    'End with a line that says Forward-Looking Statements, followed by one paragraph with a standard ',
    'forward-looking statements disclaimer that refers to the Private Securities Litigation Reform Act of 1995. ',
    'Write every date in the form Month D, YYYY (for example, March 5, 2025). ',
    'Facts to use. Company name: ', company_name, ' (the "Company"). Industry: ', industry, '. ',
    'Incident: ', attack_type, '. Affected system: the Company''s ', affected_system, '. ',
    'Location: the Company''s facility in ', location, '. ',
    'The Company first detected the incident on ', discovery_text, '; state this date explicitly. ',
    IFF(states_materiality_date,
        CONCAT('On ', materiality_text, ', the Company determined that the incident was material; ',
               'state this date explicitly. Do not mention any other dates. '),
        CONCAT('Do not say when the Company determined the incident was material and do not give any date ',
               'for that determination; you may say the Company has determined the incident is material, ',
               'without a date. Do not mention any date other than the detection date. ')),
    'Mention the affected system and the location by name. ',
    'Do not mention the filing date, real companies, or real people.'
  ) AS gen_prompt
  FROM p
),
gen AS (
  SELECT pr.*, TRIM(AI_COMPLETE('llama3.3-70b', gen_prompt)) AS section_text
  FROM prompts pr
)
SELECT accession_number, ticker, company_name, '8-K' AS form_type, filing_date, report_date,
       gen_prompt, section_text,
       section_text ILIKE '%' || discovery_text   || '%'    AS discovery_date_in_text,
       section_text ILIKE '%' || materiality_text || '%'    AS materiality_date_in_text,
       section_text ILIKE '%forward-looking statement%'     AS has_disclaimer,
       REGEXP_COUNT(section_text, '\\n\\s*\\n') + 1          AS text_blocks,
       TRUE AS is_synthetic
FROM gen;

-- Check: did the model follow the facts? (leaks should be 0, missing dates should be 0)
SELECT COUNT(*)                                                                    AS filings,
       ROUND(AVG(LENGTH(f.section_text)))                                          AS avg_chars,
       MIN(f.text_blocks)                                                          AS min_blocks,
       MAX(f.text_blocks)                                                          AS max_blocks,
       COUNT_IF(f.section_text ILIKE 'Item 1.05%')                                 AS starts_with_item_105,
       COUNT_IF(f.has_disclaimer)                                                  AS with_disclaimer,
       COUNT_IF(f.discovery_date_in_text)                                          AS discovery_date_written,
       COUNT_IF(t.states_materiality_date)                                         AS truth_stated,
       COUNT_IF(t.states_materiality_date AND f.materiality_date_in_text)          AS stated_and_written,
       COUNT_IF(NOT t.states_materiality_date AND f.materiality_date_in_text)      AS leaked_when_not_stated
FROM SYN_FILINGS f JOIN SYN_TRUTH t USING (ticker);

SELECT ticker, LEFT(section_text, 900) AS preview FROM SYN_FILINGS ORDER BY ticker LIMIT 2;


-- @@STEP 3: SYN_EXTRACTIONS - the SAME date-extraction prompt as sql/03_ai_layer.sql
CREATE OR REPLACE TABLE SYN_EXTRACTIONS AS
WITH prompts AS (
  SELECT accession_number, ticker, filing_date, report_date,
         CONCAT(
           'You read SEC Form 8-K Item 1.05 cybersecurity incident disclosures. ',
           'Return ONLY a JSON object and no other text, with these keys: ',
           '"discovery_date": the date the company first detected or became aware of the incident, as YYYY-MM-DD; ',
           '"materiality_date": the date the company determined the incident was material, as YYYY-MM-DD; ',
           '"evidence": a short exact quote from the text that states the materiality date, or null. ',
           'Use null for any date the text does not explicitly state. Do not guess or infer dates. ',
           'Filing text: ', LEFT(section_text, 12000)) AS extract_prompt
  FROM SYN_FILINGS
),
x AS (
  SELECT p.*, AI_COMPLETE('llama3.3-70b', extract_prompt) AS llm_raw FROM prompts p
),
j AS (
  SELECT x.*, TRY_PARSE_JSON(REGEXP_SUBSTR(llm_raw, '\\{.*\\}', 1, 1, 's')) AS parsed FROM x
)
SELECT accession_number, ticker, filing_date, report_date, extract_prompt, llm_raw,
       parsed IS NOT NULL                              AS parsed_ok,
       TRY_TO_DATE(parsed:discovery_date::STRING)      AS extracted_discovery_date,
       TRY_TO_DATE(parsed:materiality_date::STRING)    AS extracted_materiality_date,
       parsed:evidence::STRING                         AS evidence,
       TRUE AS is_synthetic
FROM j;

-- Check: every filing got a parseable answer
SELECT COUNT(*) AS extractions, COUNT_IF(parsed_ok) AS parsed_ok,
       COUNT_IF(extracted_discovery_date IS NOT NULL)   AS with_discovery,
       COUNT_IF(extracted_materiality_date IS NOT NULL) AS with_materiality
FROM SYN_EXTRACTIONS;


-- @@STEP 4: SYN_TIMELINESS and SYN_ACCURACY - extraction and the 4-day check vs the truth
--   Same clock as sql/04: extracted materiality date if stated, else the
--   cover-page report date; business days counted through DW.DIM_DATE.
CREATE OR REPLACE TABLE SYN_TIMELINESS AS
WITH b AS (
  SELECT t.ticker, t.files_late, t.true_business_days, t.report_date, t.filing_date,
         e.extracted_materiality_date,
         COALESCE(e.extracted_materiality_date, t.report_date)                    AS clock_start,
         IFF(e.extracted_materiality_date IS NOT NULL,
             'Stated in filing', 'Fallback: report date')                          AS date_source
  FROM SYN_TRUTH t JOIN SYN_EXTRACTIONS e USING (ticker)
),
m AS (
  SELECT b.ticker, COUNT_IF(dd.is_business_day) AS business_days
  FROM b
  LEFT JOIN BREACHWATCH.DW.DIM_DATE dd
    ON dd.calendar_date >  b.clock_start
   AND dd.calendar_date <= b.filing_date
  GROUP BY b.ticker
)
SELECT b.*,
       IFF(b.clock_start > b.filing_date, NULL, m.business_days) AS measured_business_days,
       CASE
         WHEN b.clock_start > b.filing_date THEN 'Check: date after filing'
         WHEN m.business_days <= 4          THEN 'On time'
         ELSE 'Late'
       END AS measured_status,
       TRUE AS is_synthetic
FROM b JOIN m USING (ticker);

CREATE OR REPLACE TABLE SYN_ACCURACY AS
WITH c AS (
  SELECT t.*, f.discovery_date_in_text, f.materiality_date_in_text, f.has_disclaimer,
         e.parsed_ok, e.extracted_discovery_date, e.extracted_materiality_date,
         e.extracted_materiality_date IS NOT NULL AS pred_stated,
         tl.measured_status, tl.date_source
  FROM SYN_TRUTH t
  JOIN SYN_FILINGS f     USING (ticker)
  JOIN SYN_EXTRACTIONS e USING (ticker)
  JOIN SYN_TIMELINESS tl USING (ticker)
),
s AS (
  SELECT
    COUNT(*)                                                                         AS n,
    COUNT_IF(discovery_date_in_text)                                                 AS disc_written,
    COUNT_IF(states_materiality_date)                                                AS stated,
    COUNT_IF(states_materiality_date AND materiality_date_in_text)                   AS stated_written,
    COUNT_IF(NOT states_materiality_date)                                            AS not_stated,
    COUNT_IF(NOT states_materiality_date AND materiality_date_in_text)               AS leaked_text,
    COUNT_IF(has_disclaimer)                                                         AS disclaimer,
    COUNT_IF(parsed_ok)                                                              AS parsed,
    COUNT_IF(extracted_discovery_date = discovery_date)                              AS disc_exact,
    COUNT_IF(pred_stated AND states_materiality_date)                                AS tp,
    COUNT_IF(pred_stated AND NOT states_materiality_date)                            AS fp,
    COUNT_IF(NOT pred_stated AND states_materiality_date)                            AS fn,
    COUNT_IF(pred_stated AND states_materiality_date
             AND extracted_materiality_date = materiality_date)                      AS mat_exact,
    COUNT_IF(pred_stated AND NOT states_materiality_date AND materiality_date_in_text)     AS fp_leak,
    COUNT_IF(pred_stated AND NOT states_materiality_date AND NOT materiality_date_in_text) AS fp_invented,
    COUNT_IF(files_late)                                                             AS late_true,
    COUNT_IF(files_late AND measured_status = 'Late')                                AS late_caught,
    COUNT_IF(NOT files_late AND measured_status = 'Late')                            AS false_alarm,
    COUNT_IF(NOT files_late AND measured_status = 'Late'
             AND date_source = 'Fallback: report date')                              AS false_alarm_fallback,
    COUNT_IF(measured_status = 'Check: date after filing')                           AS check_after,
    COUNT_IF((measured_status = 'Late') = files_late)                                AS agree
  FROM c
),
r AS (
  SELECT 1 AS ord, 'Generation' AS area, 'Synthetic filings written' AS metric, n::STRING AS result, '' AS target, n, n AS d FROM s
  UNION ALL SELECT 2,  'Generation', 'Discovery date written in the text',              NULL, 'all', disc_written, n          FROM s
  UNION ALL SELECT 3,  'Generation', 'Materiality date written (truth: stated)',        NULL, 'all', stated_written, stated   FROM s
  UNION ALL SELECT 4,  'Generation', 'Materiality date leaked (truth: not stated)',     NULL, '0',   leaked_text, not_stated  FROM s
  UNION ALL SELECT 5,  'Generation', 'Forward-looking disclaimer present',              NULL, 'all', disclaimer, n            FROM s
  UNION ALL SELECT 10, 'Extraction', 'Model reply parsed as JSON',                      NULL, 'all', parsed, n                FROM s
  UNION ALL SELECT 11, 'Extraction', 'Discovery date exact match',                      NULL, 'high', disc_exact, n           FROM s
  UNION ALL SELECT 12, 'Extraction', 'Materiality "stated" precision',                  NULL, 'high', tp, tp + fp             FROM s
  UNION ALL SELECT 13, 'Extraction', 'Materiality "stated" recall',                     NULL, 'high', tp, tp + fn             FROM s
  UNION ALL SELECT 14, 'Extraction', 'Materiality date exact (when found and stated)',  NULL, 'high', mat_exact, tp           FROM s
  UNION ALL SELECT 15, 'Extraction', 'Materiality date returned though not stated',     fp::STRING, '0', NULL, NULL           FROM s
  UNION ALL SELECT 16, 'Extraction', '  of which the date was in the text (leak)',      fp_leak::STRING, '', NULL, NULL       FROM s
  UNION ALL SELECT 17, 'Extraction', '  of which invented by the model',                fp_invented::STRING, '0', NULL, NULL  FROM s
  UNION ALL SELECT 20, '4-day check', 'True late filers',                               NULL, '~15%', late_true, n            FROM s
  UNION ALL SELECT 21, '4-day check', 'Late filers caught',                             NULL, 'all', late_caught, late_true   FROM s
  UNION ALL SELECT 22, '4-day check', 'On-time filers wrongly flagged late',            NULL, '0', false_alarm, n - late_true FROM s
  UNION ALL SELECT 23, '4-day check', '  of which used the cover-page date fallback',   false_alarm_fallback::STRING, '', NULL, NULL FROM s
  UNION ALL SELECT 24, '4-day check', 'Status "Check: date after filing"',              check_after::STRING, '0', NULL, NULL  FROM s
  UNION ALL SELECT 25, '4-day check', 'Late/on-time verdict agrees with truth',         NULL, 'all', agree, n                 FROM s
)
SELECT ord, area, metric,
       COALESCE(result, n::STRING || ' of ' || d::STRING
                || IFF(d > 0, ' (' || ROUND(100 * n / d)::STRING || '%)', '')) AS result,
       target,
       TRUE AS is_synthetic
FROM r;

SELECT area, metric, result, target FROM SYN_ACCURACY ORDER BY ord;


-- @@STEP 5: SYN_ELEMENTS / SYN_ELEMENTS_LABELED / SYN_CHUNKS_V2 - the v2 method from sql/06
--   Synthetic text is plain text, so its parts are split on line breaks
--   (the real filings are split on HTML block tags in sql/05). The labelling
--   prompt, the fallback rule and the chunk-building rules are the same as 06.
CREATE OR REPLACE TABLE SYN_ELEMENTS AS
SELECT f.accession_number, f.ticker, f.company_name,
       s.index              AS element_index,
       TRIM(s.value)        AS element_text,
       LENGTH(TRIM(s.value)) AS chars,
       CASE
         WHEN LOWER(TRIM(s.value)) RLIKE '.*(forward-looking statement|safe harbor|private securities litigation reform act).*'
              THEN 'BOILERPLATE'
         WHEN LENGTH(TRIM(s.value)) <= 120 AND NOT (TRIM(s.value) RLIKE '.*[.!?:;,]$')
              THEN 'TITLE'
         ELSE 'NARRATIVE'
       END AS rule_label,
       TRUE AS is_synthetic
FROM SYN_FILINGS f,
     LATERAL SPLIT_TO_TABLE(f.section_text, '\n') s
WHERE LENGTH(TRIM(s.value)) > 0;

CREATE OR REPLACE TABLE SYN_ELEMENTS_LABELED AS
WITH prompts AS (
  SELECT e.*,
         CONCAT(
           'You label parts of an SEC Form 8-K cybersecurity incident report. ',
           'Reply with exactly one word and nothing else. ',
           'HEADING = a section heading or title. ',
           'LEGAL = legal boilerplate, such as a forward-looking statements disclaimer or safe harbor notice. ',
           'BODY = text that states facts about the company or the incident. ',
           'Text: ', LEFT(e.element_text, 600)) AS label_prompt
  FROM SYN_ELEMENTS e
),
llm AS (
  SELECT p.*, AI_COMPLETE('llama3.3-70b', label_prompt) AS llm_raw FROM prompts p
)
SELECT accession_number, ticker, company_name, element_index, element_text, chars, rule_label,
       label_prompt, llm_raw,
       COALESCE(REGEXP_SUBSTR(UPPER(llm_raw), 'HEADING|LEGAL|BODY'),
                CASE rule_label WHEN 'TITLE' THEN 'HEADING'
                                WHEN 'BOILERPLATE' THEN 'LEGAL'
                                ELSE 'BODY' END) AS llm_label,
       TRUE AS is_synthetic
FROM llm;

CREATE OR REPLACE TABLE SYN_CHUNKS_V2 AS
WITH ctx AS (
  SELECT l.*,
         LAST_VALUE(IFF(llm_label = 'HEADING', element_text, NULL)) IGNORE NULLS
           OVER (PARTITION BY accession_number ORDER BY element_index
                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS section_title
  FROM SYN_ELEMENTS_LABELED l
)
SELECT accession_number, ticker, company_name,
       ROW_NUMBER() OVER (PARTITION BY accession_number ORDER BY element_index) - 1 AS chunk_index,
       section_title,
       COALESCE(section_title || ': ', '') || element_text AS chunk_text,
       AI_EMBED('snowflake-arctic-embed-m',
                COALESCE(section_title || ': ', '') || element_text) AS embedding,
       TRUE AS is_synthetic
FROM ctx
WHERE llm_label = 'BODY'
  AND chars >= 40;

-- Check: labels vs rules, and pieces per filing (expect every synthetic filing to have pieces)
SELECT llm_label, rule_label, COUNT(*) AS parts
FROM SYN_ELEMENTS_LABELED GROUP BY llm_label, rule_label ORDER BY llm_label, parts DESC;

SELECT (SELECT COUNT(*) FROM SYN_TRUTH)                 AS companies,
       COUNT(DISTINCT accession_number)                 AS filings_with_pieces,
       COUNT(*)                                         AS pieces,
       COUNT_IF(section_title IS NOT NULL)              AS pieces_with_heading,
       COUNT_IF(chunk_text ILIKE '%forward-looking statement%') AS legal_pieces_kept
FROM SYN_CHUNKS_V2;


-- @@STEP 6: SYN_QUESTIONS / SYN_RETRIEVAL_RESULTS - one question per company, search real + synthetic
--   The question uses the company's unique combination of facts and never
--   its name. Questions get the query instruction from sql/07; chunks do not.
CREATE OR REPLACE TABLE SYN_QUESTIONS AS
WITH q AS (
  SELECT company_no AS q_id, ticker AS expected_ticker,
         'Which ' || industry || ' company reported ' || attack_type || ' affecting its '
           || affected_system || ' at its facility in ' || location || '?' AS question
  FROM SYN_TRUTH
)
SELECT q_id, expected_ticker, question,
       AI_EMBED('snowflake-arctic-embed-m',
                'Represent this sentence for searching relevant passages: ' || question) AS q_embedding,
       TRUE AS is_synthetic
FROM q;

CREATE OR REPLACE TABLE SYN_RETRIEVAL_RESULTS AS
WITH corpus AS (
  SELECT ticker, chunk_text, embedding, 'REAL'      AS chunk_source FROM BREACHWATCH.MARTS.FILING_CHUNKS_V2
  UNION ALL
  SELECT ticker, chunk_text, embedding, 'SYNTHETIC' AS chunk_source FROM SYN_CHUNKS_V2
)
SELECT q.q_id, q.expected_ticker, c.ticker AS retrieved_ticker, c.chunk_source, c.chunk_text,
       VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) AS score,
       ROW_NUMBER() OVER (PARTITION BY q.q_id
                          ORDER BY VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) DESC) AS rnk,
       TRUE AS is_synthetic
FROM SYN_QUESTIONS q CROSS JOIN corpus c
QUALIFY rnk <= 5;

CREATE OR REPLACE TABLE SYN_RETRIEVAL_SCORE AS
WITH per_q AS (
  SELECT q_id,
         MAX(IFF(retrieved_ticker = expected_ticker, 1, 0))           AS hit,
         MAX(IFF(retrieved_ticker = expected_ticker, 1.0 / rnk, 0))   AS rr,
         AVG(IFF(retrieved_ticker = expected_ticker, 1, 0))           AS prec,
         MAX(IFF(rnk = 1 AND chunk_source = 'REAL', 1, 0))            AS real_first
  FROM SYN_RETRIEVAL_RESULTS
  GROUP BY q_id
)
SELECT COUNT(*)                                                 AS questions,
       (SELECT COUNT(*) FROM BREACHWATCH.MARTS.FILING_CHUNKS_V2) AS real_chunks,
       (SELECT COUNT(*) FROM SYN_CHUNKS_V2)                      AS synthetic_chunks,
       SUM(hit)                                                 AS hits_top5,
       ROUND(AVG(hit) * 100)                                    AS hit_rate_top5_pct,
       ROUND(AVG(rr), 2)                                        AS mrr,
       ROUND(AVG(prec) * 100)                                   AS precision_top5_pct,
       SUM(real_first)                                          AS real_chunk_ranked_first,
       TRUE AS is_synthetic
FROM per_q;

SELECT * EXCLUDE is_synthetic FROM SYN_RETRIEVAL_SCORE;

-- Misses: questions whose company is not in the top 5
SELECT q.q_id, q.expected_ticker, q.question,
       r.retrieved_ticker AS top1_ticker, r.chunk_source AS top1_source
FROM SYN_QUESTIONS q
JOIN SYN_RETRIEVAL_RESULTS r ON r.q_id = q.q_id AND r.rnk = 1
WHERE NOT EXISTS (SELECT 1 FROM SYN_RETRIEVAL_RESULTS h
                  WHERE h.q_id = q.q_id AND h.retrieved_ticker = q.expected_ticker)
ORDER BY q.q_id;


-- @@STEP 7: SYN_COST - tokens actually used, and credits per company for sizing larger runs
--   Rates measured in this account (SNOWFLAKE.ACCOUNT_USAGE.CORTEX_AISQL_USAGE_HISTORY,
--   2026-12-04): llama3.3-70b 0.432 credits / 1M tokens, arctic-embed-m 0.03 / 1M.
--   Token counts from AI_COUNT_TOKENS on the stored prompts and replies.
--   (llm_raw is a VARIANT, so it is cast to STRING: AI_COUNT_TOKENS returns NULL for a VARIANT.)
--   Warehouse time is NOT included (see the run log for elapsed time).
CREATE OR REPLACE TABLE SYN_COST AS
WITH u AS (
  SELECT 1 AS ord, 'Write filings' AS stage, 'llama3.3-70b' AS model, COUNT(*) AS calls,
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', gen_prompt))   AS input_tokens,
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', section_text)) AS output_tokens
  FROM SYN_FILINGS
  UNION ALL
  SELECT 2, 'Extract dates', 'llama3.3-70b', COUNT(*),
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', extract_prompt)),
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', llm_raw::STRING))
  FROM SYN_EXTRACTIONS
  UNION ALL
  SELECT 3, 'Label parts', 'llama3.3-70b', COUNT(*),
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', label_prompt)),
         SUM(AI_COUNT_TOKENS('ai_complete', 'llama3.3-70b', llm_raw::STRING))
  FROM SYN_ELEMENTS_LABELED
  UNION ALL
  SELECT 4, 'Embed pieces', 'snowflake-arctic-embed-m', COUNT(*),
         SUM(AI_COUNT_TOKENS('ai_embed', 'snowflake-arctic-embed-m', chunk_text)), 0
  FROM SYN_CHUNKS_V2
  UNION ALL
  SELECT 5, 'Embed questions', 'snowflake-arctic-embed-m', COUNT(*),
         SUM(AI_COUNT_TOKENS('ai_embed', 'snowflake-arctic-embed-m',
             'Represent this sentence for searching relevant passages: ' || question)), 0
  FROM SYN_QUESTIONS
)
SELECT u.*,
       input_tokens + output_tokens AS tokens,
       (input_tokens + output_tokens) / 1e6 * IFF(model = 'llama3.3-70b', 0.432, 0.03) AS ai_credits,
       TRUE AS is_synthetic
FROM u;

SELECT stage, model, calls, input_tokens, output_tokens, ROUND(ai_credits, 4) AS ai_credits
FROM SYN_COST ORDER BY ord;

-- Projection: AI credits scale with the number of companies
SELECT (SELECT COUNT(*) FROM SYN_TRUTH)                              AS companies_run,
       ROUND(SUM(ai_credits), 4)                                     AS ai_credits_this_run,
       ROUND(SUM(ai_credits) / (SELECT COUNT(*) FROM SYN_TRUTH), 5)  AS ai_credits_per_company,
       ROUND(SUM(ai_credits) / (SELECT COUNT(*) FROM SYN_TRUTH) * 250,  3) AS ai_credits_at_250,
       ROUND(SUM(ai_credits) / (SELECT COUNT(*) FROM SYN_TRUTH) * 500,  3) AS ai_credits_at_500,
       ROUND(SUM(ai_credits) / (SELECT COUNT(*) FROM SYN_TRUTH) * 1000, 3) AS ai_credits_at_1000
FROM SYN_COST;


-- @@STEP 8: SYN_SUMMARY - one table with the key results
CREATE OR REPLACE TABLE SYN_SUMMARY AS
SELECT ord, area, metric, result, target, TRUE AS is_synthetic FROM SYN_ACCURACY
UNION ALL
SELECT 30, 'Retrieval', 'Search corpus (real + synthetic pieces)',
       real_chunks::STRING || ' real + ' || synthetic_chunks::STRING || ' synthetic', '', TRUE
FROM SYN_RETRIEVAL_SCORE
UNION ALL
SELECT 31, 'Retrieval', 'Hit rate top 5 (query instruction on)',
       hits_top5::STRING || ' of ' || questions::STRING || ' (' || hit_rate_top5_pct::STRING || '%)', 'high', TRUE
FROM SYN_RETRIEVAL_SCORE
UNION ALL
SELECT 32, 'Retrieval', 'MRR', mrr::STRING, 'close to 1', TRUE FROM SYN_RETRIEVAL_SCORE
UNION ALL
SELECT 33, 'Retrieval', 'Precision top 5', precision_top5_pct::STRING || '%', '', TRUE FROM SYN_RETRIEVAL_SCORE
UNION ALL
SELECT 34, 'Retrieval', 'Questions where a REAL filing ranked first', real_chunk_ranked_first::STRING, '0', TRUE
FROM SYN_RETRIEVAL_SCORE
UNION ALL
SELECT 40, 'Cost', 'AI credits used (tokens x measured rate)', ROUND(SUM(ai_credits), 4)::STRING, '', TRUE
FROM SYN_COST;

SELECT area, metric, result, target FROM SYN_SUMMARY ORDER BY ord;

-- Every row in the schema is marked synthetic (expect 0 in every column)
SELECT (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_TRUTH)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_FILINGS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_EXTRACTIONS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_TIMELINESS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_ACCURACY)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_ELEMENTS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_ELEMENTS_LABELED)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_CHUNKS_V2)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_QUESTIONS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_RETRIEVAL_RESULTS)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_RETRIEVAL_SCORE)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_COST)
     + (SELECT COUNT_IF(NOT is_synthetic) FROM SYN_SUMMARY) AS rows_not_marked_synthetic;
