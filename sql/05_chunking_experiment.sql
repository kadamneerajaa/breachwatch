-- =====================================================================
-- BreachWatch: 05 - Chunking experiment (research paper implementation)
-- Paper: "Financial Report Chunking for Effective Retrieval Augmented
--         Generation", Jimeno Yepes et al., arXiv:2402.05131 (2024)
--
-- BEFORE : MARTS.FILING_CHUNKS            fixed 1,200-character pieces
-- AFTER  : MARTS.FILING_CHUNKS_STRUCTURED cut along the filing's own
--          structure (paragraphs and headings), paragraphs never split,
--          each chunk labelled with its heading, legal boilerplate removed
--
-- Then both versions answer the same test questions and are scored.
-- Run ONE STEP AT A TIME (highlight the step, then Run).
-- Nothing existing is changed: only new tables are created.
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
USE SCHEMA BREACHWATCH.MARTS;

-- ---------------------------------------------------------------------
-- STEP 1. Break every filing into its structural elements
--   Every closing paragraph/div/list/table-row tag and every line break
--   becomes a boundary, so each element is one paragraph or heading.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FILING_ELEMENTS AS
WITH marked AS (
  SELECT d.accession_number,
         REGEXP_REPLACE(
           REGEXP_REPLACE(
             REGEXP_REPLACE(
               REGEXP_REPLACE(d.raw_html, '</(p|div|li|tr|h[1-6]|table)>|<br\\s*/?>', '|||', 1, 0, 'i'),
             '<[^>]+>', ' '),
           '&[#a-zA-Z0-9]+;', ' '),
         '[ \\t\\r\\n]+', ' ') AS marked_text
  FROM BREACHWATCH.RAW.FILING_DOCUMENTS d
)
SELECT m.accession_number,
       s.index              AS element_index,
       TRIM(s.value)        AS element_text
FROM marked m,
     LATERAL SPLIT_TO_TABLE(m.marked_text, '|||') s
WHERE LENGTH(TRIM(s.value)) > 0;

-- Check: elements per filing (expect 44 filings, dozens to hundreds of elements each)
SELECT COUNT(DISTINCT accession_number) AS filings, COUNT(*) AS elements FROM FILING_ELEMENTS;


-- ---------------------------------------------------------------------
-- STEP 2. Keep only the Item 1.05 section and label each element
--   TITLE       = short line without ending punctuation (a heading)
--   BOILERPLATE = legal disclaimer text (forward-looking statements etc.)
--   NARRATIVE   = everything else
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FILING_ELEMENTS_TYPED AS
WITH pos AS (
  SELECT e.*,
         MIN(IFF(LOWER(element_text) LIKE '%item 1.05%', element_index, NULL))
           OVER (PARTITION BY accession_number) AS start_idx
  FROM FILING_ELEMENTS e
),
endp AS (
  SELECT p.*,
         MIN(IFF(element_index > start_idx
                 AND (LOWER(element_text) LIKE '%item 9.01%' OR LOWER(element_text) LIKE 'signature%'),
                 element_index, NULL))
           OVER (PARTITION BY accession_number) AS end_idx
  FROM pos p
)
SELECT accession_number, element_index, element_text,
       LENGTH(element_text) AS chars,
       CASE
         WHEN LOWER(element_text) RLIKE '.*(forward-looking statement|safe harbor|private securities litigation reform act).*'
              THEN 'BOILERPLATE'
         WHEN LENGTH(element_text) <= 120 AND NOT (element_text RLIKE '.*[.!?:;,]$')
              THEN 'TITLE'
         ELSE 'NARRATIVE'
       END AS element_type
FROM endp
WHERE start_idx IS NOT NULL
  AND element_index >= start_idx
  AND (end_idx IS NULL OR element_index < end_idx)
  AND NOT (element_text RLIKE '^[0-9 ]+$');          -- drop page numbers

-- Check: element types inside the Item 1.05 sections
SELECT element_type, COUNT(*) AS elements, ROUND(AVG(chars)) AS avg_chars
FROM FILING_ELEMENTS_TYPED GROUP BY element_type ORDER BY elements DESC;


-- ---------------------------------------------------------------------
-- STEP 3. Build structure-based chunks and embed them (Cortex)
--   * A new section starts at every heading.
--   * Inside a section, whole paragraphs are grouped up to ~1,200 chars
--     (same budget as BEFORE, so the comparison is fair) - a paragraph
--     is never cut in the middle.
--   * Each chunk starts with its section heading as context.
--   * Boilerplate paragraphs are left out.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FILING_CHUNKS_STRUCTURED AS
WITH kept AS (
  SELECT t.*, f.ticker, f.company_name, f.form_type, f.filing_date
  FROM FILING_ELEMENTS_TYPED t
  JOIN FILINGS f ON f.accession_number = t.accession_number
  WHERE t.element_type <> 'BOILERPLATE'
),
sections AS (
  SELECT k.*,
         SUM(IFF(element_type = 'TITLE', 1, 0))
           OVER (PARTITION BY accession_number ORDER BY element_index
                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS section_no
  FROM kept k
),
sized AS (
  SELECT s.*,
         FLOOR((SUM(chars) OVER (PARTITION BY accession_number, section_no ORDER BY element_index
                                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) - chars) / 1200) AS part_no,
         MAX(IFF(element_type = 'TITLE', element_text, NULL))
           OVER (PARTITION BY accession_number, section_no) AS section_title
  FROM sections s
),
grouped AS (
  SELECT accession_number,
         ANY_VALUE(ticker)        AS ticker,
         ANY_VALUE(company_name)  AS company_name,
         ANY_VALUE(form_type)     AS form_type,
         ANY_VALUE(filing_date)   AS filing_date,
         section_no, part_no,
         ANY_VALUE(section_title) AS section_title,
         LISTAGG(IFF(element_type = 'TITLE', NULL, element_text), ' ')
           WITHIN GROUP (ORDER BY element_index) AS body,
         COUNT(*)                 AS element_count
  FROM sized
  GROUP BY accession_number, section_no, part_no
)
SELECT accession_number, ticker, company_name, form_type, filing_date,
       ROW_NUMBER() OVER (PARTITION BY accession_number ORDER BY section_no, part_no) - 1 AS chunk_index,
       section_title,
       element_count,
       COALESCE(section_title || ': ', '') || body AS chunk_text,
       AI_EMBED('snowflake-arctic-embed-m',
                                       COALESCE(section_title || ': ', '') || body) AS embedding
FROM grouped
WHERE LENGTH(body) >= 30;

-- Check: every filing still has chunks (expect 44)
SELECT COUNT(DISTINCT accession_number) AS filings_with_chunks, COUNT(*) AS chunks
FROM FILING_CHUNKS_STRUCTURED;


-- ---------------------------------------------------------------------
-- STEP 4. Test questions (the "answer key")
--   Each question is written in plain words WITHOUT the company name.
--   expected_ticker = the company whose filing answers it.
--   check_pattern   = a phrase that must appear in that company's filing,
--                     used to confirm the answer key is right.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE EVAL_QUESTIONS AS
SELECT column1::NUMBER AS q_id, column2::STRING AS question,
       column3::STRING AS expected_ticker, column4::STRING AS check_pattern,
       AI_EMBED('snowflake-arctic-embed-m', column2) AS q_embedding
FROM VALUES
  (1,  'An attacker got into the email accounts of the company''s top executives',            'MSFT', '%senior leadership%'),
  (2,  'A state-sponsored hacker accessed the company''s cloud email system',                  'HPE',  '%cloud%'),
  (3,  'Hackers attacked a subsidiary that processes healthcare payments and claims',         'UNH',  '%change healthcare%'),
  (4,  'Operations at the company''s factories in Mexico were disrupted',                     'KTCC', '%ju_rez%'),
  (5,  'The company had to cancel a planned event because of the attack',                     'WYTC', '%seminar%'),
  (6,  'An outage at a software provider used by car dealerships affected the business',     'SAH',  '%cdk%'),
  (7,  'Encrypted systems hurt the company''s ability to fulfill customer orders',            'VFC',  '%fulfill%'),
  (8,  'Ransomware encrypted some internal systems and files were taken',                     'BDN',  '%encrypt%'),
  (9,  'Systems for title insurance and settlement services were taken offline',              'FAF',  '%title%'),
  (10, 'Production at some of the company''s facilities was temporarily halted',              'NUE',  '%production%');

-- Keep only questions whose answer key is confirmed by the filing text
CREATE OR REPLACE TABLE EVAL_SET AS
SELECT q.*
FROM EVAL_QUESTIONS q
WHERE EXISTS (SELECT 1 FROM FILINGS f
              WHERE f.ticker = q.expected_ticker
                AND f.section_text ILIKE q.check_pattern);

-- Check: which questions were confirmed (aim for 8-10)
SELECT q.q_id, q.expected_ticker, q.question,
       IFF(s.q_id IS NULL, 'DROPPED (not confirmed)', 'KEPT') AS status
FROM EVAL_QUESTIONS q LEFT JOIN EVAL_SET s ON s.q_id = q.q_id
ORDER BY q.q_id;


-- ---------------------------------------------------------------------
-- STEP 5. Run every test question against BOTH versions, keep the top 5
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE EVAL_RESULTS AS
WITH scored AS (
  SELECT 'BEFORE: fixed-size' AS version, q.q_id, c.ticker, c.chunk_text,
         VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) AS score
  FROM EVAL_SET q CROSS JOIN FILING_CHUNKS c
  UNION ALL
  SELECT 'AFTER: structure-based', q.q_id, c.ticker, c.chunk_text,
         VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding)
  FROM EVAL_SET q CROSS JOIN FILING_CHUNKS_STRUCTURED c
)
SELECT version, q_id, ticker, chunk_text, score,
       ROW_NUMBER() OVER (PARTITION BY version, q_id ORDER BY score DESC) AS rnk,
       chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                             '%private securities litigation reform act%') AS is_boilerplate
FROM scored
QUALIFY rnk <= 5;


-- ---------------------------------------------------------------------
-- STEP 6. THE SCORECARD (before vs after)
--   hit_rate_top5    : share of questions where the right company shows up in the top 5
--   mrr              : how high the first right answer ranks (1.0 = always first)
--   precision_top5   : share of all top-5 results that are from the right company
--   boilerplate_top5 : share of top-5 results that are legal boilerplate (lower = better)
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
       COUNT(*)                   AS questions,
       ROUND(AVG(hit)    * 100)   AS hit_rate_top5_pct,
       ROUND(AVG(rr), 2)          AS mrr,
       ROUND(AVG(prec)   * 100)   AS precision_top5_pct,
       ROUND(AVG(boiler) * 100)   AS boilerplate_top5_pct
FROM per_q
GROUP BY version
ORDER BY version DESC;

-- Efficiency: how many chunks, how big, how much text is sent to the embedding model
SELECT 'BEFORE: fixed-size' AS version, COUNT(*) AS chunks,
       ROUND(AVG(LENGTH(chunk_text))) AS avg_chars, SUM(LENGTH(chunk_text)) AS total_chars_embedded,
       COUNT_IF(chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                                      '%private securities litigation reform act%')) AS boilerplate_chunks
FROM FILING_CHUNKS
UNION ALL
SELECT 'AFTER: structure-based', COUNT(*),
       ROUND(AVG(LENGTH(chunk_text))), SUM(LENGTH(chunk_text)),
       COUNT_IF(chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                                      '%private securities litigation reform act%'))
FROM FILING_CHUNKS_STRUCTURED;

-- Per-question detail: where did each version find the right company? (rank 1-5, NULL = missed)
SELECT s.q_id, s.expected_ticker, s.question,
       MIN(IFF(r.version LIKE 'BEFORE%' AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS before_rank,
       MIN(IFF(r.version LIKE 'AFTER%'  AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS after_rank
FROM EVAL_SET s
LEFT JOIN EVAL_RESULTS r ON r.q_id = s.q_id
GROUP BY s.q_id, s.expected_ticker, s.question
ORDER BY s.q_id;


-- =====================================================================
-- LIVE DEMO QUERIES (run these in the presentation)
-- =====================================================================
-- DEMO 1. Same question, BEFORE: top 5 from fixed-size chunks
SET question = 'ransomware attack disrupted operations';

SELECT company_name, LEFT(chunk_text, 250) AS passage,
       VECTOR_COSINE_SIMILARITY(embedding,
         AI_EMBED('snowflake-arctic-embed-m', $question)) AS score
FROM FILING_CHUNKS
ORDER BY score DESC
LIMIT 5;

-- DEMO 2. Same question, AFTER: top 5 from structure-based chunks
SELECT company_name, section_title, LEFT(chunk_text, 250) AS passage,
       VECTOR_COSINE_SIMILARITY(embedding,
         AI_EMBED('snowflake-arctic-embed-m', $question)) AS score
FROM FILING_CHUNKS_STRUCTURED
ORDER BY score DESC
LIMIT 5;
