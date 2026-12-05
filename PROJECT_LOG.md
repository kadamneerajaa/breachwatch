# BreachWatch: Project Log

A dated record of what we built and the decisions behind it. Earlier dates are approximate to the week.

| When | What we did | Decision and why |
|---|---|---|
| Sep–early Oct 2026 | Explored topics: TaxFill AI (rejected), then an SEC 10-K risk-factor analyzer | Chose BreachWatch: SEC cyber-incident disclosures are new (Dec 2023), public, and pose a clear question: did companies report on time? |
| Week of Oct 12 | Proposal: problem, data sources, architecture | Planned an assistant that checks disclosure timeliness with evidence from filings |
| Week of Oct 19 | Wrote `discover_tickers.py` and `edgar_ingest.py` | Used EDGAR full-text search only to find candidates, then kept filings by the SEC's official Item 1.05 tag, because text search over-matches |
| Week of Oct 19 | Loaded 44 filings (20 companies) into Snowflake RAW via a stage and `COPY INTO` | Kept raw data exactly as received (ELT), so everything can be reprocessed |
| Week of Oct 19 | v1 timeliness check (`02_load_and_query.sql`) | All 19 original 8-Ks within 4 business days of the cover-page date; that date is company-chosen, so we needed the real dates from the text |
| Week of Oct 19 | Cortex AI layer (`03_ai_layer.sql`): section extraction, chunking, embeddings, date extraction, semantic search, RAG | Trial account blocked Cortex ("not available for trial accounts"), so we moved to the class account; Mistral Large 2 had been retired, so we switched to Llama 3.3 with cross-region inference |
| Week of Oct 19 | Finding: only 1 of 19 original filings states its materiality date | Model returns null instead of guessing; raw outputs stored for audit |
| Week of Oct 26 | Midpoint presentation | Feedback: explain *why* behind each choice, in plain language |
| Week of Oct 26 | Kimball dimensional model (`04_dimensional_model.sql`) | Two grains (incident, filing); accumulating snapshot; holiday-aware date dimension fixed Lee Enterprises (3 business days, not 4); "unknown" date row keeps incidents without a materiality date in every join; amendments linked by company + cover-page date, 0 orphans |
| Week of Nov 2 | Research paper: Financial Report Chunking for Effective RAG (Jimeno Yepes et al., 2024) | Targets our observed problem: legal boilerplate dominating search results |
| Week of Nov 2 | Experiment v1 (`05_chunking_experiment.sql`): structure-based chunks, rule-based labels, 9-question answer key | Boilerplate in top 5 fell 62% → 0%, but hit rate fell 33% → 22%: rules found only 34 headings in 44 filings |
| Week of Nov 2 | Experiment v2 (`06_llm_labeling.sql`): Llama 3.3 labels each paragraph | 71 headings and 19 more boilerplate paragraphs found; hit rate 44%; text embedded halved |
| Nov 7 | Research paper showcase | — |
| Week of Nov 23 | First Streamlit in Snowflake app | Built inside Snowflake for a reliable live walkthrough with no extra hosting |
| Week of Nov 23 | Decided not to build a custom MCP server | Professor left it optional; prioritized a complete, working application |
| Nov 30 | Submitted repository link and project description | — |
| Dec 4 | Class account out of credits; moved to a new trial account | New accounts reject the legacy functions ("New accounts are blocked from using legacy SNOWFLAKE.CORTEX functions"), so every script moved to `AI_COMPLETE` and `AI_EMBED`; AI functions on the trial were enabled by adding a payment method |
| Dec 4 | Automated the pipeline with the Snowflake CLI and Claude Code (`CLAUDE.md`) | Rebuilt scripts 01–06 end to end in the new account from the raw files; every check and score matched the original run |
| Dec 4 | Experiment 07 (`07_query_instruction.sql`): search questions embedded with the model's query instruction | Reading every miss showed rankings near random; with the instruction, hit rate 44% → 100% and MRR 0.11 → 0.89, with 0% boilerplate |
| Dec 4 | App: overview charts, incident explorer, cited Q&A, research tab with an instruction switch, CSV downloads, light/dark-safe styling | Stryker left out of timing charts because only its amendments are in the data |
| Dec 4 | Synthetic test layer (`08_synthetic.sql`, `scripts/run_step.sh`), 50 then 1,000 fictional companies in a separate schema | Measures accuracy against known answers: discovery dates 100%, late filers 150 of 150 caught; exposed that the cover-page fallback flags 20% of on-time filers as late, so those are reported as "cannot verify"; 1,000 companies in 8 min 51 s for about 1.2 credits |
| Dec 4 | `09_synthetic_views.sql` creates the `V_SUMMARY` and `V_SAMPLES` views | Gives the app's Accuracy & scale tab display-ready results: one row per metric, and truth vs pipeline for every synthetic company |
| Dec 4 | App v5 adds an "Accuracy & scale test" tab | Shows the synthetic results and truth vs pipeline for any fictional company |
| Dec 5 | Final presentation | — |
