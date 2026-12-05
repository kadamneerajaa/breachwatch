# BreachWatch: notes for Claude Code

## Project
BreachWatch tracks SEC Form 8-K Item 1.05 cybersecurity incident filings (Dec 2023 onward):
did companies report within four business days, and what do their filings leave out?
DAMG 6300 group project; final presentation Dec 5, 2026.

## Running SQL
- Use the Snowflake CLI with the default connection `breachwatch`:
  - one query: `snow sql -q "SELECT ..."`
  - a file: `snow sql -f sql/<file>.sql`
- Database `BREACHWATCH`, warehouse `COMPUTE_WH`.
- Schemas:
  - `RAW`: filings exactly as downloaded (FILINGS_METADATA, FILING_DOCUMENTS)
  - `MARTS`: FILINGS (Item 1.05 section), FILING_CHUNKS (old fixed-size), FILING_CHUNKS_V2 (element-based, LLM-labelled),
    FILING_ELEMENTS_LABELED, INCIDENT_DATE_EXTRACTIONS, INCIDENTS, EVAL_SET, EVAL_RESULTS
  - `DW`: Kimball star schema (DIM_DATE, DIM_COMPANY, DIM_FORM_TYPE, DIM_DISCLOSURE_PROFILE, FCT_FILING, FCT_CYBER_INCIDENT)
  - `SYNTHETIC`: synthetic test layer from 08 (SYN_TRUTH, SYN_FILINGS, SYN_EXTRACTIONS, SYN_CHUNKS_V2, SYN_ACCURACY, SYN_SUMMARY, ...;
    every row `is_synthetic = TRUE`) and the app views from 09 (V_SUMMARY, V_SAMPLES)
- Cortex models in use: `llama3.3-70b` via AI_COMPLETE, `snowflake-arctic-embed-m` via AI_EMBED. This account blocks the legacy SNOWFLAKE.CORTEX.COMPLETE and EMBED_TEXT_768 functions; never use them.
- Embedding: search questions are embedded with the prefix
  'Represent this sentence for searching relevant passages: ' (see `sql/07_query_instruction.sql`);
  documents and chunks are embedded without it.

## Rules
- Ask before running anything that drops, replaces or deletes existing tables or rows
  (DROP, CREATE OR REPLACE on an existing table, DELETE, TRUNCATE). Prefer creating new tables.
- Real SEC data and synthetic data must stay distinguishable: every synthetic row carries `is_synthetic = TRUE`,
  and findings are computed on real data only.
- Never write passwords, tokens or `~/.snowflake/config.toml` into the repository.
- Keep `data/` (raw filings) out of git.

## Repository layout
- `ingestion/`: Python EDGAR collection scripts
- `sql/`: 01 to 09, run in order
- `results/`: saved script outputs
- `app/`: Streamlit in Snowflake app
- `docs/`: diagrams and presentations
