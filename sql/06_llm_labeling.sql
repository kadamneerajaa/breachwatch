-- =====================================================================
-- BreachWatch: 06 - The paper's full method (version 2)
--
-- Version 1 (05) sorted the parts of each report with simple rules.
-- The paper uses a MODEL to label each part, and cuts one piece per
-- element. Version 2 does the same:
--   * Cortex (llama3.3-70b) labels every part: HEADING, BODY or LEGAL
--   * one piece per story paragraph (BODY), never grouped or split
--   * each piece starts with the nearest heading above it
--   * LEGAL parts (fine print) are left out
-- Then version 2 answers the same test questions as BEFORE and v1.
--
-- Needs 05_chunking_experiment.sql to have run first.
-- Run ONE STEP AT A TIME (highlight the step, then Run).
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
USE SCHEMA BREACHWATCH.MARTS;

-- ---------------------------------------------------------------------
-- STEP 7. The model labels every part of the Item 1.05 section
--   (about 300 short calls; give it 1-3 minutes)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FILING_ELEMENTS_LLM AS
SELECT t.*,
       AI_COMPLETE('llama3.3-70b', CONCAT(
         'You label parts of an SEC Form 8-K cybersecurity incident report. ',
         'Reply with exactly one word and nothing else. ',
         'HEADING = a section heading or title. ',
         'LEGAL = legal boilerplate, such as a forward-looking statements disclaimer or safe harbor notice. ',
         'BODY = text that states facts about the company or the incident. ',
         'Text: ', LEFT(t.element_text, 600))) AS llm_raw
FROM FILING_ELEMENTS_TYPED t;

-- Keep a clean label (falls back to the v1 rule if the model's reply is unclear)
CREATE OR REPLACE TABLE FILING_ELEMENTS_LABELED AS
SELECT accession_number, element_index, element_text, chars,
       element_type AS rule_label,
       COALESCE(REGEXP_SUBSTR(UPPER(llm_raw), 'HEADING|LEGAL|BODY'),
                CASE element_type WHEN 'TITLE' THEN 'HEADING'
                                  WHEN 'BOILERPLATE' THEN 'LEGAL'
                                  ELSE 'BODY' END) AS llm_label
FROM FILING_ELEMENTS_LLM;

-- Check: how the model labelled the parts, compared with the v1 rules
SELECT llm_label, rule_label, COUNT(*) AS parts
FROM FILING_ELEMENTS_LABELED
GROUP BY llm_label, rule_label
ORDER BY llm_label, parts DESC;


-- ---------------------------------------------------------------------
-- STEP 8. Build version 2 pieces: one per story paragraph, with its heading
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FILING_CHUNKS_V2 AS
WITH lab AS (
  SELECT l.*, f.ticker, f.company_name, f.form_type, f.filing_date
  FROM FILING_ELEMENTS_LABELED l
  JOIN FILINGS f ON f.accession_number = l.accession_number
),
ctx AS (
  SELECT lab.*,
         LAST_VALUE(IFF(llm_label = 'HEADING', element_text, NULL)) IGNORE NULLS
           OVER (PARTITION BY accession_number ORDER BY element_index
                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS section_title
  FROM lab
)
SELECT accession_number, ticker, company_name, form_type, filing_date,
       ROW_NUMBER() OVER (PARTITION BY accession_number ORDER BY element_index) - 1 AS chunk_index,
       section_title,
       COALESCE(section_title || ': ', '') || element_text AS chunk_text,
       AI_EMBED('snowflake-arctic-embed-m',
                                       COALESCE(section_title || ': ', '') || element_text) AS embedding
FROM ctx
WHERE llm_label = 'BODY'
  AND chars >= 40;

-- Check: pieces per version 2 (expect 44 filings) and how many got a heading
SELECT COUNT(DISTINCT accession_number) AS filings, COUNT(*) AS pieces,
       COUNT_IF(section_title IS NOT NULL) AS pieces_with_heading
FROM FILING_CHUNKS_V2;


-- ---------------------------------------------------------------------
-- STEP 9. Run the same test questions against version 2
-- ---------------------------------------------------------------------
ALTER TABLE EVAL_RESULTS ALTER COLUMN version SET DATA TYPE VARCHAR(100);
DELETE FROM EVAL_RESULTS WHERE version = 'AFTER v2: model-labelled';

INSERT INTO EVAL_RESULTS (version, q_id, ticker, chunk_text, score, rnk, is_boilerplate)
SELECT 'AFTER v2: model-labelled', q_id, ticker, chunk_text, score, rnk, is_boilerplate
FROM (
  SELECT q.q_id, c.ticker, c.chunk_text,
         VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) AS score,
         ROW_NUMBER() OVER (PARTITION BY q.q_id
                            ORDER BY VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) DESC) AS rnk,
         c.chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                                 '%private securities litigation reform act%') AS is_boilerplate
  FROM EVAL_SET q CROSS JOIN FILING_CHUNKS_V2 c
  QUALIFY rnk <= 5
);


-- ---------------------------------------------------------------------
-- STEP 10. THE SCORECARD: before vs v1 vs v2
-- ---------------------------------------------------------------------
WITH per_q AS (
  SELECT r.version, r.q_id,
         MAX(IFF(r.ticker = s.expected_ticker, 1, 0))           AS hit,
         MAX(IFF(r.ticker = s.expected_ticker, 1.0 / r.rnk, 0)) AS rr,
         AVG(IFF(r.ticker = s.expected_ticker, 1, 0))           AS prec,
         AVG(IFF(r.is_boilerplate, 1, 0))                       AS boiler
  FROM EVAL_RESULTS r
  JOIN EVAL_SET s ON s.q_id = r.q_id
  GROUP BY r.version, r.q_id
)
SELECT version,
       COUNT(*)                 AS questions,
       ROUND(AVG(hit)    * 100) AS hit_rate_top5_pct,
       ROUND(AVG(rr), 2)        AS mrr,
       ROUND(AVG(prec)   * 100) AS precision_top5_pct,
       ROUND(AVG(boiler) * 100) AS boilerplate_top5_pct
FROM per_q
GROUP BY version
ORDER BY version DESC;

-- Efficiency for all three versions
SELECT 'BEFORE: fixed-size' AS version, COUNT(*) AS pieces,
       ROUND(AVG(LENGTH(chunk_text))) AS avg_chars, SUM(LENGTH(chunk_text)) AS total_chars_embedded
FROM FILING_CHUNKS
UNION ALL
SELECT 'AFTER: structure-based', COUNT(*), ROUND(AVG(LENGTH(chunk_text))), SUM(LENGTH(chunk_text))
FROM FILING_CHUNKS_STRUCTURED
UNION ALL
SELECT 'AFTER v2: model-labelled', COUNT(*), ROUND(AVG(LENGTH(chunk_text))), SUM(LENGTH(chunk_text))
FROM FILING_CHUNKS_V2;

-- Per question: rank of the right company in each version (NULL = not in top 5)
SELECT s.q_id, s.expected_ticker, s.question,
       MIN(IFF(r.version = 'BEFORE: fixed-size'       AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS before_rank,
       MIN(IFF(r.version = 'AFTER: structure-based'   AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS v1_rank,
       MIN(IFF(r.version = 'AFTER v2: model-labelled' AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS v2_rank
FROM EVAL_SET s
LEFT JOIN EVAL_RESULTS r ON r.q_id = s.q_id
GROUP BY s.q_id, s.expected_ticker, s.question
ORDER BY s.q_id;


-- =====================================================================
-- DEMO 3. Same search on version 2 (run with the SET line)
-- =====================================================================
SET question = 'ransomware attack disrupted operations';

SELECT company_name, section_title, LEFT(chunk_text, 250) AS passage,
       VECTOR_COSINE_SIMILARITY(embedding,
         AI_EMBED('snowflake-arctic-embed-m', $question)) AS score
FROM FILING_CHUNKS_V2
ORDER BY score DESC
LIMIT 5;
