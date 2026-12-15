# BreachWatch

Did public companies report their cyberattacks to the SEC on time, and what do their reports leave out?

**Live app:** https://breachwatch.streamlit.app/ (a snapshot of the Snowflake app; the AI answers and searches are saved results from the live Cortex version)
## Overview

Since December 18, 2023, US public companies must disclose a material cybersecurity incident on Form 8-K, Item 1.05, within four business days of deciding the incident is material. The clock starts at that decision, not at discovery, and most filings never state when the decision was made.

BreachWatch collects every Item 1.05 filing from SEC EDGAR, links each original report to its amendments as one incident, and uses Snowflake Cortex AI to label each filing's parts, extract discovery and materiality dates with evidence quotes, check timeliness on a holiday-aware business-day calendar, and answer plain-English questions with cited sources. A Streamlit app inside Snowflake puts it all on screen.

**Competency question:** *Did this company report its cyberattack on time, and does its report say when it decided the attack was serious?*

**Key findings (real SEC data only)**

- Only **1 of 20** incidents states when the company judged the attack material.
- Measured from the date each company chose, all 19 incidents with an original 8-K were filed within four business days.
- Measured from discovery, some took far longer: HPE took **43 days**.

## Data

| | |
|---|---|
| Source | SEC EDGAR (full-text search, submissions API, filing archive) |
| Filings | 44 Form 8-K and 8-K/A filings tagged Item 1.05 |
| Companies / incidents | 20 / 20 |
| Period | December 2023 to June 2026 |
| Synthetic test set | 1,000 fictional companies with known answers, kept in a separate schema |

## Architecture

```
SEC EDGAR
   │  Python: ingestion/discover_tickers.py → ingestion/edgar_ingest.py
   ▼
┌──────────────────────────── Snowflake: BREACHWATCH ────────────────────────────┐
│  RAW        filings exactly as downloaded (metadata JSON + full HTML)           │
│   │  SQL: isolate the Item 1.05 section                                         │
│   ▼                                                                             │
│  MARTS      sections · parts · labelled search pieces · embeddings · AI dates   │
│   │         Cortex AI: AI_COMPLETE (llama3.3-70b) · AI_EMBED (arctic-embed-m)   │
│   ▼                                                                             │
│  DW         Kimball star schema: incident timelines + filing facts              │
│                                                                                 │
│  SYNTHETIC  1,000 fictional companies with known answers (accuracy and scale)   │
└──────────────────────────────────────────┬──────────────────────────────────────┘
                                           ▼
            Streamlit in Snowflake app: Overview · Incident explorer ·
            Ask BreachWatch · Research · Accuracy & scale test
```

Everything after collection runs inside Snowflake, so data never leaves the warehouse. The whole system is scripted (SQL 01–09) and was rebuilt end to end in a new Snowflake account with Claude Code and the Snowflake CLI. Diagrams and slides are in [`docs/`](docs/).

### Data flow

1. **Collect** filings by the SEC's official Item 1.05 tag (full-text search over-matches).
2. **Store raw**: HTML and metadata, unchanged.
3. **Isolate** the Item 1.05 section (found in 44 of 44).
4. **Split by structure**: paragraphs and headings from the HTML tags (2,618 parts).
5. **AI labels each part**: heading, fact, or legal fine print; fine print is dropped.
6. **Embed** one piece per paragraph with its heading attached (149 pieces); search questions use the model's query instruction.
7. **Extract dates**: discovery and materiality, with a supporting quote; null when not stated.
8. **Model and serve**: incident timelines in the star schema; cited answers in the app.

Steps 4–6 implement element-based chunking from [Jimeno Yepes et al., 2024](https://arxiv.org/abs/2402.05131).

## Data model (DW schema)

| Table | Type | Grain / rows |
|---|---|---|
| `FCT_CYBER_INCIDENT` | Accumulating snapshot | 1 row per incident · 20 |
| `FCT_FILING` | Transaction fact | 1 row per filing · 44 |
| `DIM_COMPANY` | Dimension, natural key = SEC CIK | 20 |
| `DIM_DATE` | Role-playing calendar with weekday and federal-holiday flags; row −1 = unknown | 1,462 |
| `DIM_DISCLOSURE_PROFILE` | Junk dimension: date source, materiality stated, timeliness status | 8 |
| `DIM_FORM_TYPE` | 8-K original / 8-K/A amendment | 2 |

Design decisions: Kimball over Inmon 3NF and Data Vault (simple joins, one source system); two grains, because deadlines belong to incidents and text belongs to filings; an "unknown" date row so incidents without a materiality date stay in every join; CIK rather than ticker, because tickers change.

## Tech stack, and why

| Tool | Used for | Why |
|---|---|---|
| Python (`requests`) | Collecting filings | Scriptable, respects SEC rate limits and User-Agent rules |
| Snowflake | Storage, transformation, data model | Raw, curated and modelled layers in one place; native vector type |
| Cortex `AI_COMPLETE` (llama3.3-70b) | Part labelling, date extraction, cited answers | Runs next to the data; model swappable by name |
| Cortex `AI_EMBED` (snowflake-arctic-embed-m) | Semantic search | Built in, 768 dimensions, no separate vector database |
| Streamlit in Snowflake | The application | No extra hosting; reads the data directly |
| Snowflake CLI + Claude Code | Running and rebuilding the pipeline | Repeatable, scripted runs |

New Snowflake accounts block the legacy `SNOWFLAKE.CORTEX.COMPLETE` and `EMBED_TEXT_768` functions; every script here uses `AI_COMPLETE` and `AI_EMBED`.

## Results

### Search, on 9 hand-checked questions (each answer confirmed in the filing text), top 5 results

| Version | Fine print in top 5 | Right company in top 5 | MRR |
|---|---|---|---|
| Fixed-size chunks | 62% | 33% | 0.16 |
| Paper method (element-based, LLM-labelled) | 0% | 44% | 0.11 |
| Fixed-size + query instruction | 31% | 89% | 0.89 |
| **Paper method + query instruction** | **0%** | **100%** | **0.89** |

Text sent for embedding: 159,740 → 78,999 characters.

### Accuracy and scale, on 1,000 synthetic companies with known answers

| Check | Result |
|---|---|
| Discovery date extracted exactly | 100% |
| Stated materiality dates found (recall / precision) | 100% / 97% |
| Materiality dates invented when none was stated | 8 of 700 |
| Late filers caught by the four-day check | 150 of 150 |
| On-time filers flagged late (cover-page fallback) | 174 of 850 (20%) |
| Search over 149 real + 4,000 synthetic pieces (hit rate / MRR) | 89% / 0.71 |
| Run time / credits | 8 min 51 s / about 1.2 credits |

The fallback errors all point toward "late", never toward missing a late filer, so incidents without a stated materiality date are reported as "cannot verify".

## Repository structure

```
breachwatch/
├── ingestion/        discover_tickers.py, edgar_ingest.py
├── sql/              01_snowflake_setup.sql … 09_synthetic_views.sql (run in order)
├── app/              breachwatch_app_v5.py (Streamlit in Snowflake)
├── scripts/          run_step.sh (runs 08 step by step)
├── results/          saved outputs of every script (out_01 … out_09)
├── docs/             final presentation, architecture and data model diagrams
├── CLAUDE.md         notes for running the pipeline with Claude Code
├── PROJECT_LOG.md
└── README.md
```

## Setup

**Requirements:** Python 3.10+, the [Snowflake CLI](https://docs.snowflake.com/en/developer-guide/snowflake-cli/installation/installation), and a Snowflake account with AI functions enabled (trial accounts need a payment method added before AI functions work).

1. **Collect the filings**
   ```bash
   python3 -m pip install -r requirements.txt
   export SEC_USER_AGENT="Your Name your.email@example.com"
   python3 ingestion/edgar_ingest.py --tickers $(python3 ingestion/discover_tickers.py)
   ```
2. **Connect the CLI** (`snow connection add`, then `snow connection set-default <name>`): role with CREATE DATABASE rights, warehouse `COMPUTE_WH`.
3. **Create the structure:** `snow sql -f sql/01_snowflake_setup.sql`
4. **Upload the filings**
   ```bash
   snow stage copy data/raw/filings_metadata.jsonl @BREACHWATCH.RAW.EDGAR_STAGE/metadata/
   snow stage copy data/raw @BREACHWATCH.RAW.EDGAR_STAGE/docs/ --recursive
   ```
5. **Build:** run `sql/02` through `sql/07` with `snow sql -f`, in order.
6. **Synthetic test:** `for n in 1 2 3 4 5 6 7 8; do scripts/run_step.sh $n run.log || break; done` (size set by `n_companies` in `sql/08_synthetic.sql`).
7. **Synthetic views:** `snow sql -f sql/09_synthetic_views.sql` (creates `V_SUMMARY` and `V_SAMPLES` for the app's Accuracy & scale tab).
8. **App:** in Snowsight, create a Streamlit app in `BREACHWATCH.MARTS` on `COMPUTE_WH`, paste `app/breachwatch_app_v5.py`, and click Run.

Raw filings (`data/`) and credentials are not committed.

## Limitations

- Only 9 hand-checked questions on real filings.
- Synthetic search questions are a best case, since their wording matches the generated text closely.
- One known labelling error: a "Table of Contents" link read as a heading.
- Companies rarely state the materiality date, so most timeliness cannot be verified from the filing itself.

## Next steps

- More real data: incidents reported under Item 8.01 and 10-K cybersecurity sections
- Stock-price reaction on the shared company and date dimensions
- Keyword search alongside semantic search
- MCP tools so AI assistants can query BreachWatch
- Scheduled ingestion as new filings arrive

See [PROJECT_LOG.md](PROJECT_LOG.md) for the full history.
