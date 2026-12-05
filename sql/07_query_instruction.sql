-- =====================================================================
-- BreachWatch: 07 - Query-instruction experiment
--
-- snowflake-arctic-embed-m is trained to expect search QUERIES to start
-- with an instruction ("Represent this sentence for searching relevant
-- passages: "), while the passages being searched are embedded as plain
-- text. Scripts 05 and 06 embedded the questions without it.
--
-- This script re-embeds ONLY the test questions with the instruction and
-- re-runs the top-5 retrieval against the existing document embeddings:
--   FILING_CHUNKS     (fixed-size)        -> 'BEFORE + query instruction'
--   FILING_CHUNKS_V2  (model-labelled)    -> 'AFTER v2 + query instruction'
--
-- Nothing existing is changed: EVAL_SET and the chunk tables are only
-- read; EVAL_RESULTS only gets the two new versions added.
-- Needs 05 and 06 to have run first. Safe to re-run.
-- =====================================================================
USE WAREHOUSE COMPUTE_WH;
USE SCHEMA BREACHWATCH.MARTS;

-- ---------------------------------------------------------------------
-- STEP 11. Same questions, embedded with the query instruction
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE EVAL_SET_Q AS
SELECT q_id, question, expected_ticker, check_pattern,
       AI_EMBED('snowflake-arctic-embed-m',
                'Represent this sentence for searching relevant passages: ' || question) AS q_embedding
FROM EVAL_SET;

-- Check: same questions as EVAL_SET (expect 9 and 9)
SELECT (SELECT COUNT(*) FROM EVAL_SET)   AS eval_set_questions,
       (SELECT COUNT(*) FROM EVAL_SET_Q) AS eval_set_q_questions;


-- ---------------------------------------------------------------------
-- STEP 12. Top-5 retrieval with the new question embeddings
-- ---------------------------------------------------------------------
DELETE FROM EVAL_RESULTS
WHERE version IN ('BEFORE + query instruction', 'AFTER v2 + query instruction');

INSERT INTO EVAL_RESULTS (version, q_id, ticker, chunk_text, score, rnk, is_boilerplate)
SELECT version, q_id, ticker, chunk_text, score, rnk, is_boilerplate
FROM (
  SELECT 'BEFORE + query instruction' AS version, q.q_id, c.ticker, c.chunk_text,
         VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) AS score,
         ROW_NUMBER() OVER (PARTITION BY q.q_id
                            ORDER BY VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) DESC) AS rnk,
         c.chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                                 '%private securities litigation reform act%') AS is_boilerplate
  FROM EVAL_SET_Q q CROSS JOIN FILING_CHUNKS c
  QUALIFY rnk <= 5
  UNION ALL
  SELECT 'AFTER v2 + query instruction', q.q_id, c.ticker, c.chunk_text,
         VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding),
         ROW_NUMBER() OVER (PARTITION BY q.q_id
                            ORDER BY VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) DESC),
         c.chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                                 '%private securities litigation reform act%')
  FROM EVAL_SET_Q q CROSS JOIN FILING_CHUNKS_V2 c
  QUALIFY ROW_NUMBER() OVER (PARTITION BY q.q_id
                             ORDER BY VECTOR_COSINE_SIMILARITY(c.embedding, q.q_embedding) DESC) <= 5
);


-- ---------------------------------------------------------------------
-- STEP 13. THE SCORECARD: all five versions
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
ORDER BY CASE version
           WHEN 'BEFORE: fixed-size'           THEN 1
           WHEN 'BEFORE + query instruction'   THEN 2
           WHEN 'AFTER: structure-based'       THEN 3
           WHEN 'AFTER v2: model-labelled'     THEN 4
           WHEN 'AFTER v2 + query instruction' THEN 5
         END;

-- Per question: rank of the right company in each version (NULL = not in top 5)
SELECT s.q_id, s.expected_ticker, s.question,
       MIN(IFF(r.version = 'BEFORE: fixed-size'           AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS before_rank,
       MIN(IFF(r.version = 'BEFORE + query instruction'   AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS before_q_rank,
       MIN(IFF(r.version = 'AFTER: structure-based'       AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS v1_rank,
       MIN(IFF(r.version = 'AFTER v2: model-labelled'     AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS v2_rank,
       MIN(IFF(r.version = 'AFTER v2 + query instruction' AND r.ticker = s.expected_ticker, r.rnk, NULL)) AS v2_q_rank
FROM EVAL_SET s
LEFT JOIN EVAL_RESULTS r ON r.q_id = s.q_id
GROUP BY s.q_id, s.expected_ticker, s.question
ORDER BY s.q_id;
