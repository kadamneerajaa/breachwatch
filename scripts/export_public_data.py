"""Export the data behind public/app.py (the Snowflake-free Streamlit Community Cloud app).

Read-only: runs SELECTs (plus AI_EMBED / AI_COMPLETE for the saved examples) with the
Snowflake CLI default connection, and writes CSV and JSON files to public/data/.

    python3 scripts/export_public_data.py
"""
import csv
import json
import subprocess
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "public" / "data"
EMBED = "snowflake-arctic-embed-m"
LLM = "llama3.3-70b"
QUERY_PREFIX = "Represent this sentence for searching relevant passages: "

# Same examples as the Ask tab in app/breachwatch_app_v5.py, plus two more
ASK_QUESTIONS = [
    "Which companies said the incident disrupted their operations, and how?",
    "Which companies said a nation-state actor was behind the attack?",
    "Did any company say customer data was stolen?",
    "Which companies said they notified law enforcement?",
    "Which companies said the incident was not expected to have a material impact on their finances?",
]
SEARCHES = [
    "ransomware attack disrupted operations",
    "unauthorized access to customer personal information",
    "nation-state threat actor accessed email accounts",
]


def run(sql):
    res = subprocess.run(["snow", "sql", "-q", sql, "--format", "json"],
                         capture_output=True, text=True, check=True)
    return json.loads(res.stdout)


def lit(text):
    """Dollar-quoted string literal (no escaping needed, unlike '...')."""
    assert "$$" not in text
    return f"$${text}$$"


def to_csv(name, sql):
    rows = run(sql)
    with open(OUT / name, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)
    print(f"{name}: {len(rows)} rows")


# Same query as search() in the v5 app
def search(table, question, k, instruct=True):
    prefix = QUERY_PREFIX if instruct else ""
    rows = run(f"""
        SELECT company_name AS COMPANY, form_type AS FORM, filing_date AS FILED,
               IFF(chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                   '%private securities litigation reform act%'), 'Yes', '') AS FINE_PRINT,
               chunk_text AS TEXT,
               ROUND(VECTOR_COSINE_SIMILARITY(embedding,
                     AI_EMBED('{EMBED}', CONCAT('{prefix}', {lit(question)}))), 3) AS SCORE
        FROM BREACHWATCH.MARTS.{table}
        ORDER BY SCORE DESC
        LIMIT {int(k)}""")
    for r in rows:
        r["SCORE"] = float(r["SCORE"])
    return rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)

    # ---- CSVs
    to_csv("incidents.csv", """
SELECT c.ticker AS TICKER, c.company_name AS COMPANY, disc.calendar_date AS DISCOVERED,
       mat.calendar_date AS MATERIALITY_DECIDED, rep.calendar_date AS REPORT_DATE,
       fst.calendar_date AS FIRST_FILED, lst.calendar_date AS LAST_UPDATE,
       f.filing_count AS FILINGS, f.amendment_count AS UPDATES,
       f.business_days_to_file AS BUSINESS_DAYS_TO_FILE,
       f.days_discovery_to_filing AS DAYS_DISCOVERY_TO_FILING,
       f.days_first_to_last_filing AS DAYS_FIRST_TO_LAST_FILING,
       p.date_source AS DATE_SOURCE, p.timeliness_status AS STATUS,
       f.materiality_evidence AS EVIDENCE
FROM BREACHWATCH.DW.FCT_CYBER_INCIDENT f
JOIN BREACHWATCH.DW.DIM_COMPANY c            ON c.company_key = f.company_key
JOIN BREACHWATCH.DW.DIM_DATE disc            ON disc.date_key = f.discovery_date_key
JOIN BREACHWATCH.DW.DIM_DATE mat             ON mat.date_key  = f.materiality_date_key
JOIN BREACHWATCH.DW.DIM_DATE rep             ON rep.date_key  = f.report_date_key
JOIN BREACHWATCH.DW.DIM_DATE fst             ON fst.date_key  = f.first_filing_date_key
JOIN BREACHWATCH.DW.DIM_DATE lst             ON lst.date_key  = f.last_filing_date_key
JOIN BREACHWATCH.DW.DIM_DISCLOSURE_PROFILE p ON p.disclosure_profile_key = f.disclosure_profile_key
ORDER BY c.ticker""")
    to_csv("filings_per_quarter.csv", """
SELECT d.year || '-Q' || d.quarter AS QUARTER, ft.filing_role AS TYPE, COUNT(*) AS FILINGS
FROM BREACHWATCH.DW.FCT_FILING f
JOIN BREACHWATCH.DW.DIM_DATE d       ON d.date_key = f.filing_date_key
JOIN BREACHWATCH.DW.DIM_FORM_TYPE ft ON ft.form_type_key = f.form_type_key
GROUP BY 1, 2 ORDER BY 1""")
    to_csv("filings.csv", """
SELECT ticker AS TICKER, company_name AS COMPANY_NAME, form_type AS FORM_TYPE,
       filing_date AS FILING_DATE, source_url AS SOURCE_URL
FROM BREACHWATCH.MARTS.FILINGS ORDER BY ticker, filing_date""")
    to_csv("filing_chunks_v2.csv", """
SELECT accession_number AS ACCESSION_NUMBER, ticker AS TICKER, company_name AS COMPANY_NAME,
       form_type AS FORM_TYPE, filing_date AS FILING_DATE, chunk_index AS CHUNK_INDEX,
       section_title AS SECTION_TITLE, chunk_text AS CHUNK_TEXT
FROM BREACHWATCH.MARTS.FILING_CHUNKS_V2 ORDER BY ticker, filing_date, chunk_index""")
    to_csv("syn_incidents.csv", """
SELECT ticker AS TICKER, company AS COMPANY, discovered AS DISCOVERED,
       materiality_decided AS MATERIALITY_DECIDED, report_date AS REPORT_DATE,
       first_filed AS FIRST_FILED, business_days_to_file AS BUSINESS_DAYS_TO_FILE,
       days_discovery_to_filing AS DAYS_DISCOVERY_TO_FILING, date_source AS DATE_SOURCE,
       status AS STATUS
FROM BREACHWATCH.SYNTHETIC.V_INCIDENTS ORDER BY ticker""")
    to_csv("syn_summary.csv", """
SELECT section AS SECTION, metric AS METRIC, value AS VALUE, detail AS DETAIL
FROM BREACHWATCH.SYNTHETIC.V_SUMMARY ORDER BY sort_order""")
    to_csv("syn_samples.csv", """
SELECT ticker AS TICKER, company_name AS COMPANY, filing_text AS FILING_TEXT,
       true_discovery AS TRUE_DISCOVERY, ai_discovery AS AI_DISCOVERY,
       true_materiality AS TRUE_MATERIALITY, ai_materiality AS AI_MATERIALITY,
       true_late AS TRUE_LATE, predicted_late AS PREDICTED_LATE, all_correct AS ALL_CORRECT
FROM BREACHWATCH.SYNTHETIC.V_SAMPLES ORDER BY ticker""")
    to_csv("eval_scorecard.csv", """
WITH per_q AS (
  SELECT r.version, r.q_id,
         MAX(IFF(r.ticker = s.expected_ticker, 1, 0))          AS hit,
         MAX(IFF(r.ticker = s.expected_ticker, 1.0 / r.rnk, 0)) AS rr,
         AVG(IFF(r.is_boilerplate, 1, 0))                      AS boiler
  FROM BREACHWATCH.MARTS.EVAL_RESULTS r
  JOIN BREACHWATCH.MARTS.EVAL_SET s ON s.q_id = r.q_id
  WHERE r.version IN ('BEFORE: fixed-size', 'AFTER v2: model-labelled',
                      'BEFORE + query instruction', 'AFTER v2 + query instruction')
  GROUP BY r.version, r.q_id
)
SELECT CASE version
         WHEN 'BEFORE: fixed-size'           THEN '1 Fixed-size'
         WHEN 'AFTER v2: model-labelled'     THEN '2 Paper method'
         WHEN 'BEFORE + query instruction'   THEN '3 Fixed-size + instruction'
         ELSE                                     '4 Paper method + instruction'
       END AS VERSION,
       ROUND(AVG(boiler) * 100) AS "Fine print in top 5 (%) ↓",
       ROUND(AVG(hit) * 100)    AS "Right company in top 5 (%) ↑",
       ROUND(AVG(rr) * 100)     AS "Ranking score, MRR×100 ↑"
FROM per_q GROUP BY 1 ORDER BY 1""")

    # ---- Ask: same retrieval and AI_COMPLETE prompt as the v5 Ask tab
    asks = []
    for ask in ASK_QUESTIONS:
        hits = search("FILING_CHUNKS_V2", ask, 6)
        excerpts = "\n\n".join(
            f"[{i + 1}] {r['COMPANY']} ({r['FORM']}, filed {r['FILED']}): {r['TEXT']}" for i, r in enumerate(hits))
        prompt = ("Answer the question using ONLY the numbered SEC filing excerpts below. "
                  "Name the company for every fact and cite the excerpt number like [1]. "
                  "If the excerpts do not answer the question, say so.\n\n"
                  f"Question: {ask}\n\nExcerpts:\n{excerpts}")
        answer = run(f"SELECT AI_COMPLETE('{LLM}', {lit(prompt)}) AS A")[0]["A"]
        if isinstance(answer, str) and answer.strip().startswith('"'):
            try:
                answer = json.loads(answer)
            except ValueError:
                pass
        asks.append({"question": ask, "answer": answer, "sources": hits})
        print(f"ask: {ask[:50]}... {len(hits)} sources")
    (OUT / "ask_examples.json").write_text(json.dumps({"model": LLM, "examples": asks}, indent=2), encoding="utf-8")

    # ---- Research: top 5 from both versions, with and without the query instruction
    searches = []
    for sq in SEARCHES:
        res = {"query": sq}
        for key, instruct in (("with", True), ("without", False)):
            res[key] = {"old": search("FILING_CHUNKS", sq, 5, instruct),
                        "new": search("FILING_CHUNKS_V2", sq, 5, instruct)}
        searches.append(res)
        print(f"search: {sq}")
    (OUT / "research_searches.json").write_text(json.dumps({"searches": searches}, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
