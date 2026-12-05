# =====================================================================
# BreachWatch: final demo app (Streamlit in Snowflake)
# Tabs: Overview | Incident explorer | Ask BreachWatch | Research
# Reads from BREACHWATCH.DW (star schema) and BREACHWATCH.MARTS (AI layer)
# =====================================================================
import json
import streamlit as st
import pandas as pd
import altair as alt
from snowflake.snowpark.context import get_active_session

st.set_page_config(page_title="BreachWatch", page_icon="🛡️", layout="wide")
try:
    session = get_active_session()
except Exception:
    # newer Streamlit-in-Snowflake runtimes connect this way instead
    session = st.connection("snowflake").session()

NAVY, CORAL, TEAL, GRAY = "#5B8DEF", "#E8485F", "#1FA187", "#8A96A8"  # readable on light and dark themes
EMBED = "snowflake-arctic-embed-m"
LLM = "llama3.3-70b"
# arctic-embed expects search queries (not passages) to start with this instruction
QUERY_PREFIX = "Represent this sentence for searching relevant passages: "

st.markdown(f"""
<style>
div[data-testid="stMetric"] {{background:rgba(128,128,128,0.12);border-radius:10px;padding:14px 16px;border-left:5px solid {TEAL};}}
.bw-sub {{opacity:0.75;font-size:1.05rem;margin-top:-6px;margin-bottom:12px}}
.bw-card {{background:rgba(128,128,128,0.12);border-radius:10px;padding:12px 14px;margin-bottom:10px;border-left:4px solid {NAVY}}}
.bw-card .src {{opacity:0.7;font-size:0.85rem;margin-bottom:4px}}
.bw-warn {{background:rgba(232,160,0,0.15);border-left:4px solid #E8A000;border-radius:8px;padding:10px 14px}}
.bw-ok {{background:rgba(31,161,135,0.18);border-left:4px solid {TEAL};border-radius:8px;padding:10px 14px}}
</style>
""", unsafe_allow_html=True)

st.title("🛡️ BreachWatch")
st.markdown("<div class='bw-sub'>Did public companies report their cyberattacks to the SEC on time, "
            "and what do their reports leave out? Every Form 8-K Item 1.05 filing since December 2023, "
            "analysed with Snowflake Cortex.</div>", unsafe_allow_html=True)


# ---------------------------------------------------------------- data helpers
@st.cache_data(ttl=900)
def q(sql, params=None):
    df = session.sql(sql, params=params).to_pandas() if params else session.sql(sql).to_pandas()
    return df


INCIDENTS_SQL = """
SELECT c.ticker            AS TICKER,
       c.company_name      AS COMPANY,
       disc.calendar_date  AS DISCOVERED,
       mat.calendar_date   AS MATERIALITY_DECIDED,
       rep.calendar_date   AS REPORT_DATE,
       fst.calendar_date   AS FIRST_FILED,
       lst.calendar_date   AS LAST_UPDATE,
       f.filing_count      AS FILINGS,
       f.amendment_count   AS UPDATES,
       f.business_days_to_file     AS BUSINESS_DAYS_TO_FILE,
       f.days_discovery_to_filing  AS DAYS_DISCOVERY_TO_FILING,
       f.days_first_to_last_filing AS DAYS_FIRST_TO_LAST_FILING,
       p.date_source       AS DATE_SOURCE,
       p.timeliness_status AS STATUS,
       f.materiality_evidence AS EVIDENCE
FROM BREACHWATCH.DW.FCT_CYBER_INCIDENT f
JOIN BREACHWATCH.DW.DIM_COMPANY c            ON c.company_key = f.company_key
JOIN BREACHWATCH.DW.DIM_DATE disc            ON disc.date_key = f.discovery_date_key
JOIN BREACHWATCH.DW.DIM_DATE mat             ON mat.date_key  = f.materiality_date_key
JOIN BREACHWATCH.DW.DIM_DATE rep             ON rep.date_key  = f.report_date_key
JOIN BREACHWATCH.DW.DIM_DATE fst             ON fst.date_key  = f.first_filing_date_key
JOIN BREACHWATCH.DW.DIM_DATE lst             ON lst.date_key  = f.last_filing_date_key
JOIN BREACHWATCH.DW.DIM_DISCLOSURE_PROFILE p ON p.disclosure_profile_key = f.disclosure_profile_key
ORDER BY c.ticker
"""

inc = q(INCIDENTS_SQL)
for col in ["DISCOVERED", "MATERIALITY_DECIDED", "REPORT_DATE", "FIRST_FILED", "LAST_UPDATE"]:
    inc[col] = pd.to_datetime(inc[col])

n_filings = int(q("SELECT COUNT(*) AS N FROM BREACHWATCH.DW.FCT_FILING")["N"][0])
n_stated = int((inc["DATE_SOURCE"] == "Stated in filing").sum())


def search(table, question, k=5, instruct=True):
    prefix = QUERY_PREFIX if instruct else ""
    sql = f"""
        SELECT company_name AS COMPANY, form_type AS FORM, filing_date AS FILED,
               IFF(chunk_text ILIKE ANY ('%forward-looking statement%', '%safe harbor%',
                   '%private securities litigation reform act%'), 'Yes', '') AS FINE_PRINT,
               chunk_text AS TEXT,
               ROUND(VECTOR_COSINE_SIMILARITY(embedding,
                     AI_EMBED('{EMBED}', CONCAT('{prefix}', ?))), 3) AS SCORE
        FROM BREACHWATCH.MARTS.{table}
        ORDER BY SCORE DESC
        LIMIT {int(k)}
    """
    return q(sql, [question])


tab_overview, tab_explore, tab_ask, tab_research, tab_scale = st.tabs(
    ["📊 Overview", "🏢 Incident explorer", "💬 Ask BreachWatch", "🔬 Research: before vs after",
     "🧪 Accuracy & scale test"])

# =================================================================== OVERVIEW
with tab_overview:
    show_syn = st.toggle("Include the 1,000 synthetic test companies (clearly labelled, kept in a separate schema)", value=True)
    syn = None
    if show_syn:
        try:
            syn = q("""SELECT ticker AS TICKER, company AS COMPANY, discovered AS DISCOVERED,
                              materiality_decided AS MATERIALITY_DECIDED, report_date AS REPORT_DATE,
                              first_filed AS FIRST_FILED, business_days_to_file AS BUSINESS_DAYS_TO_FILE,
                              days_discovery_to_filing AS DAYS_DISCOVERY_TO_FILING, date_source AS DATE_SOURCE,
                              status AS STATUS
                       FROM BREACHWATCH.SYNTHETIC.V_INCIDENTS""")
            for col in ["DISCOVERED", "MATERIALITY_DECIDED", "REPORT_DATE", "FIRST_FILED"]:
                syn[col] = pd.to_datetime(syn[col])
        except Exception as e:
            st.error(f"Could not read BREACHWATCH.SYNTHETIC.V_INCIDENTS: {e}")
            syn = None
    if syn is not None:
        real = inc[~inc["STATUS"].fillna("").str.contains("not in data")].copy()
        real["SOURCE"] = "Real SEC filings"
        syn["SOURCE"] = "Synthetic test companies"
        syn["FILINGS"] = 1
        syn["UPDATES"] = 0
        data = pd.concat([real, syn], ignore_index=True)
        data["VERDICT"] = data["BUSINESS_DAYS_TO_FILE"].apply(
            lambda d: "Filed after 4 business days" if pd.notna(d) and d > 4 else "Within 4 business days")
        src_scale = alt.Scale(domain=["Real SEC filings", "Synthetic test companies"], range=[TEAL, GRAY])

        k1, k2, k3, k4 = st.columns(4)
        k1.metric("Filings analysed", f"{n_filings + len(syn):,}")
        k1.caption(f"{n_filings} real + {len(syn):,} synthetic")
        k2.metric("Companies", f"{inc['TICKER'].nunique() + syn['TICKER'].nunique():,}")
        k2.caption(f"{inc['TICKER'].nunique()} real + {syn['TICKER'].nunique():,} synthetic")
        k3.metric("Filed after 4 business days", f"{(data['VERDICT'] == 'Filed after 4 business days').sum():,}")
        k3.caption("as measured by the pipeline")
        k4.metric("Real incidents stating the materiality date", f"{n_stated} of {len(inc)}")
        k4.caption("the key finding uses real filings only")

        c1, c2 = st.columns(2)
        with c1:
            st.markdown("**Business days to file**")
            st.altair_chart(alt.Chart(data.dropna(subset=["BUSINESS_DAYS_TO_FILE"])).mark_bar().encode(
                x=alt.X("BUSINESS_DAYS_TO_FILE:O", title="Business days from the deadline start to filing", axis=alt.Axis(labelAngle=0)),
                y=alt.Y("count():Q", title="Companies"),
                color=alt.Color("SOURCE:N", scale=src_scale, legend=alt.Legend(title=None, orient="top")),
                tooltip=["SOURCE", "BUSINESS_DAYS_TO_FILE", "count()"]
            ).properties(height=300), width="stretch")
            st.caption("4 or fewer = within the SEC deadline. Weekends and federal holidays are skipped.")
        with c2:
            st.markdown("**Days from discovering the attack to the first report**")
            st.altair_chart(alt.Chart(data.dropna(subset=["DAYS_DISCOVERY_TO_FILING"])).mark_bar().encode(
                x=alt.X("DAYS_DISCOVERY_TO_FILING:Q", bin=alt.Bin(maxbins=30), title="Calendar days"),
                y=alt.Y("count():Q", title="Companies"),
                color=alt.Color("SOURCE:N", scale=src_scale, legend=alt.Legend(title=None, orient="top")),
                tooltip=["SOURCE", "count()"]
            ).properties(height=300), width="stretch")
            st.caption("Discovery dates are extracted from each filing by Llama 3.3.")

        c3, c4 = st.columns(2)
        with c3:
            st.markdown("**First reports per quarter**")
            qd = data.dropna(subset=["FIRST_FILED"]).copy()
            qd["QUARTER"] = qd["FIRST_FILED"].dt.year.astype(str) + "-Q" + qd["FIRST_FILED"].dt.quarter.astype(str)
            st.altair_chart(alt.Chart(qd).mark_bar().encode(
                x=alt.X("QUARTER:N", title=None),
                y=alt.Y("count():Q", title="Incidents"),
                color=alt.Color("SOURCE:N", scale=src_scale, legend=alt.Legend(title=None, orient="top")),
                tooltip=["SOURCE", "QUARTER", "count()"]
            ).properties(height=280), width="stretch")
        with c4:
            st.markdown("**On time vs late, as measured by the pipeline**")
            st.altair_chart(alt.Chart(data).mark_bar().encode(
                x=alt.X("VERDICT:N", title=None, axis=alt.Axis(labelAngle=0, labelLimit=300)),
                y=alt.Y("count():Q", title="Companies"),
                color=alt.Color("SOURCE:N", scale=src_scale, legend=alt.Legend(title=None, orient="top")),
                xOffset="SOURCE:N",
                tooltip=["SOURCE", "VERDICT", "count()"]
            ).properties(height=280), width="stretch")

        with st.expander("See all companies as a table"):
            table = data.drop(columns=["EVIDENCE", "VERDICT"], errors="ignore").copy()
            table = table[["SOURCE"] + [c for c in table.columns if c != "SOURCE"]]
            table = table.sort_values(["SOURCE", "TICKER"])
            for c in ["DISCOVERED", "MATERIALITY_DECIDED", "REPORT_DATE", "FIRST_FILED", "LAST_UPDATE"]:
                if c in table:
                    table[c] = pd.to_datetime(table[c]).dt.strftime("%Y-%m-%d").fillna("")
            st.dataframe(table, width="stretch", hide_index=True)
            st.download_button("⬇️ Download all companies (CSV)", table.to_csv(index=False),
                               "breachwatch_all_companies.csv", "text/csv")
    else:
        k1, k2, k3, k4 = st.columns(4)
        k1.metric("Cyber-incident filings", n_filings)
        k2.metric("Companies", inc["TICKER"].nunique())
        k3.metric("Incidents (report + updates)", len(inc))
        k4.metric("State when the attack was judged material", f"{n_stated} of {len(inc)}")
        st.caption("These findings use real SEC filings only. To test accuracy and scale, we also ran the pipeline on "
                   "1,000 synthetic companies with known answers: see the 🧪 Accuracy & scale test tab.")

        c1, c2 = st.columns(2)
        with c1:
            st.markdown("**Business days to file** (from the company-chosen cover-page date)")
            timed = inc[~inc["STATUS"].fillna("").str.contains("not in data")]
            d1 = timed.dropna(subset=["BUSINESS_DAYS_TO_FILE"])
            bars = alt.Chart(d1).mark_bar(cornerRadiusTopLeft=3, cornerRadiusTopRight=3).encode(
                x=alt.X("TICKER:N", sort="-y", title=None),
                y=alt.Y("BUSINESS_DAYS_TO_FILE:Q", title="Business days", scale=alt.Scale(domain=[0, 6]), axis=alt.Axis(tickMinStep=1, format="d")),
                color=alt.condition(alt.datum.BUSINESS_DAYS_TO_FILE > 4, alt.value(CORAL), alt.value(TEAL)),
                tooltip=["COMPANY", "REPORT_DATE:T", "FIRST_FILED:T", "BUSINESS_DAYS_TO_FILE", "STATUS"])
            rule = alt.Chart(pd.DataFrame({"y": [4]})).mark_rule(color=GRAY, strokeDash=[6, 4], size=2).encode(y="y:Q")
            st.altair_chart((bars + rule).properties(height=300), width="stretch")
            st.caption("Dashed line = SEC four-business-day deadline. Weekends and federal holidays are skipped. "
                       "Stryker is left out: only its amendments are in the data, not its original 8-K.")
        with c2:
            st.markdown("**Days from discovering the attack to the first report**")
            d2 = inc[~inc["STATUS"].fillna("").str.contains("not in data")].dropna(subset=["DAYS_DISCOVERY_TO_FILING"])
            st.altair_chart(alt.Chart(d2).mark_bar(cornerRadiusTopLeft=3, cornerRadiusTopRight=3).encode(
                x=alt.X("TICKER:N", sort="-y", title=None),
                y=alt.Y("DAYS_DISCOVERY_TO_FILING:Q", title="Calendar days"),
                color=alt.condition(alt.datum.DAYS_DISCOVERY_TO_FILING > 14, alt.value(CORAL), alt.value(GRAY)),
                tooltip=["COMPANY", "DISCOVERED:T", "FIRST_FILED:T", "DAYS_DISCOVERY_TO_FILING"]
            ).properties(height=300), width="stretch")
            st.caption("Discovery dates extracted from the filing text by Llama 3.3. Red = more than two weeks.")

        c3, c4 = st.columns(2)
        with c3:
            st.markdown("**Filings per quarter**")
            qtr = q("""
                SELECT d.year || '-Q' || d.quarter AS QUARTER, ft.filing_role AS TYPE, COUNT(*) AS FILINGS
                FROM BREACHWATCH.DW.FCT_FILING f
                JOIN BREACHWATCH.DW.DIM_DATE d       ON d.date_key = f.filing_date_key
                JOIN BREACHWATCH.DW.DIM_FORM_TYPE ft ON ft.form_type_key = f.form_type_key
                GROUP BY 1, 2 ORDER BY 1
            """)
            st.altair_chart(alt.Chart(qtr).mark_bar().encode(
                x=alt.X("QUARTER:N", title=None),
                y=alt.Y("FILINGS:Q", title="Filings"),
                color=alt.Color("TYPE:N", scale=alt.Scale(domain=["Original", "Amendment"], range=[NAVY, GRAY]),
                                legend=alt.Legend(title=None, orient="top")),
                tooltip=["QUARTER", "TYPE", "FILINGS"]
            ).properties(height=280), width="stretch")
        with c4:
            st.markdown("**How long companies kept updating** (days from first report to last update)")
            d4 = inc[inc["UPDATES"] > 0]
            st.altair_chart(alt.Chart(d4).mark_bar(cornerRadiusTopLeft=3, cornerRadiusTopRight=3, color=NAVY).encode(
                x=alt.X("TICKER:N", sort="-y", title=None),
                y=alt.Y("DAYS_FIRST_TO_LAST_FILING:Q", title="Days"),
                tooltip=["COMPANY", "UPDATES", "DAYS_FIRST_TO_LAST_FILING"]
            ).properties(height=280), width="stretch")

        with st.expander("See all incidents as a table"):
            table = inc.drop(columns=["EVIDENCE"]).copy()
            for c in ["DISCOVERED", "MATERIALITY_DECIDED", "REPORT_DATE", "FIRST_FILED", "LAST_UPDATE"]:
                table[c] = table[c].dt.strftime("%Y-%m-%d").fillna("")
            st.dataframe(table, width="stretch", hide_index=True)
            st.download_button("⬇️ Download incidents (CSV)", table.to_csv(index=False),
                               "breachwatch_incidents.csv", "text/csv")


# =================================================================== EXPLORER
with tab_explore:
    options = [f"{r.TICKER} · {r.COMPANY}" for r in inc.itertuples()]
    default = next((i for i, o in enumerate(options) if o.startswith("HPE")), 0)
    choice = st.selectbox("Choose a company", options, index=default)
    ticker = choice.split(" · ")[0]
    row = inc[inc["TICKER"] == ticker].iloc[0]

    fmt = lambda d: "Not stated" if pd.isna(d) else d.strftime("%b %d, %Y")
    m1, m2, m3, m4, m5 = st.columns(5)
    m1.metric("Discovered", fmt(row.DISCOVERED))
    m2.metric("Judged material", fmt(row.MATERIALITY_DECIDED))
    m3.metric("Cover-page date", fmt(row.REPORT_DATE))
    m4.metric("First reported", fmt(row.FIRST_FILED))
    m5.metric("Updates filed", int(row.UPDATES))

    if row.DATE_SOURCE == "Stated in filing":
        st.markdown(f"<div class='bw-ok'><b>The filing states when the company judged the attack material.</b>"
                    f"<br>“{row.EVIDENCE}”</div>", unsafe_allow_html=True)
    else:
        st.markdown("<div class='bw-warn'><b>The filing never says when the company judged the attack material.</b> "
                    "So the four-day deadline can only be measured from the cover-page date the company chose.</div>",
                    unsafe_allow_html=True)

    filings = q("""SELECT filing_date AS FILED, form_type AS FORM, source_url AS URL
                   FROM BREACHWATCH.MARTS.FILINGS WHERE ticker = ? ORDER BY filing_date""", [ticker])
    filings["FILED"] = pd.to_datetime(filings["FILED"])

    events = [("Discovered", row.DISCOVERED, "Milestone"),
              ("Judged material", row.MATERIALITY_DECIDED, "Milestone"),
              ("Cover-page date", row.REPORT_DATE, "Milestone")]
    for r in filings.itertuples():
        events.append(("Original report" if r.FORM == "8-K" else "Update (8-K/A)", r.FILED, "Filing"))
    ev = pd.DataFrame(events, columns=["EVENT", "DATE", "KIND"]).dropna(subset=["DATE"])

    st.markdown("**Incident timeline**")
    timeline = alt.Chart(ev).mark_circle(size=260, opacity=1).encode(
        x=alt.X("DATE:T", title=None),
        y=alt.Y("EVENT:N", sort=list(ev["EVENT"].unique()), title=None),
        color=alt.Color("KIND:N", scale=alt.Scale(domain=["Milestone", "Filing"], range=[CORAL, NAVY]),
                        legend=alt.Legend(title=None, orient="top")),
        tooltip=["EVENT", "DATE:T"])
    st.altair_chart(timeline.properties(height=240), width="stretch")

    left, right = st.columns([1, 1])
    with left:
        st.markdown("**Filings on SEC EDGAR**")
        for r in filings.itertuples():
            label = "Original report (8-K)" if r.FORM == "8-K" else "Update (8-K/A)"
            st.markdown(f"- {label}, filed {r.FILED.strftime('%b %d, %Y')}: [open on SEC EDGAR]({r.URL})")
        st.download_button("⬇️ Download this incident (CSV)",
                           inc[inc["TICKER"] == ticker].to_csv(index=False),
                           f"breachwatch_{ticker}.csv", "text/csv")
    with right:
        with st.expander("What the original report says", expanded=False):
            said = q("""SELECT section_title AS TITLE, chunk_text AS TEXT
                        FROM BREACHWATCH.MARTS.FILING_CHUNKS_V2
                        WHERE ticker = ? AND form_type = '8-K'
                        ORDER BY filing_date, chunk_index LIMIT 4""", [ticker])
            for r in said.itertuples():
                st.markdown(f"<div class='bw-card'>{r.TEXT}</div>", unsafe_allow_html=True)

# =================================================================== ASK
with tab_ask:
    examples = ["Which companies said the incident disrupted their operations, and how?",
                "Which companies said a nation-state actor was behind the attack?",
                "Did any company say customer data was stolen?"]
    pick = st.selectbox("Try an example, or write your own below", examples)
    ask = st.text_input("Your question", pick)
    if st.button("Ask BreachWatch", type="primary") and ask:
        with st.spinner("Searching every filing and writing an answer..."):
            hits = search("FILING_CHUNKS_V2", ask, 6)
            excerpts = "\n\n".join(
                f"[{i + 1}] {r.COMPANY} ({r.FORM}, filed {r.FILED}): {r.TEXT}" for i, r in enumerate(hits.itertuples()))
            prompt = ("Answer the question using ONLY the numbered SEC filing excerpts below. "
                      "Name the company for every fact and cite the excerpt number like [1]. "
                      "If the excerpts do not answer the question, say so.\n\n"
                      f"Question: {ask}\n\nExcerpts:\n{excerpts}")
            answer = session.sql(f"SELECT AI_COMPLETE('{LLM}', ?) AS A",
                                 params=[prompt]).collect()[0]["A"]
            # AI_COMPLETE can return the text as a JSON-quoted string ("...\n..."); unwrap it
            if isinstance(answer, str) and answer.strip().startswith('"'):
                try:
                    answer = json.loads(answer)
                except ValueError:
                    pass
        st.markdown("#### Answer")
        st.markdown(answer)
        st.markdown("#### Sources")
        for i, r in enumerate(hits.itertuples()):
            st.markdown(f"<div class='bw-card'><div class='src'>[{i + 1}] {r.COMPANY} · {r.FORM} · filed {r.FILED} "
                        f"· match {r.SCORE}</div>{r.TEXT[:400]}…</div>", unsafe_allow_html=True)
        st.caption(f"Answer by {LLM} in Snowflake Cortex, using only the six best-matching passages.")

# =================================================================== RESEARCH
with tab_research:
    st.markdown("Applying **“Financial Report Chunking for Effective Retrieval Augmented Generation”** "
                "(Jimeno Yepes et al., 2024): cut reports along their structure instead of at a fixed length, "
                "label the parts with a model, and drop legal fine print.")
    sq = st.text_input("Search both versions", "ransomware attack disrupted operations")
    instruct = st.toggle("Add the search instruction to the question (the embedding model’s recommended query format)", value=True)
    tag = "with" if instruct else "without"
    if sq:
        a, b = st.columns(2)
        with a:
            st.markdown(f"**Old version** · cut at a fixed length ({tag} instruction)")
            old = search("FILING_CHUNKS", sq, 5, instruct)
            st.dataframe(old[["COMPANY", "FINE_PRINT", "TEXT", "SCORE"]], width="stretch", hide_index=True)
            st.metric("Fine print in results", f"{(old['FINE_PRINT'] == 'Yes').sum()} of {len(old)}")
        with b:
            st.markdown(f"**New version** · the paper’s method ({tag} instruction)")
            new = search("FILING_CHUNKS_V2", sq, 5, instruct)
            st.dataframe(new[["COMPANY", "FINE_PRINT", "TEXT", "SCORE"]], width="stretch", hide_index=True)
            st.metric("Fine print in results", f"{(new['FINE_PRINT'] == 'Yes').sum()} of {len(new)}")

    score = q("""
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
        FROM per_q GROUP BY 1 ORDER BY 1
    """)
    long = score.melt(id_vars="VERSION", var_name="METRIC", value_name="VALUE")
    st.markdown("**Results on our hand-checked test questions**")
    st.altair_chart(alt.Chart(long).mark_bar().encode(
        x=alt.X("METRIC:N", title=None, axis=alt.Axis(labelAngle=0, labelLimit=260),
                sort=["Fine print in top 5 (%) ↓", "Right company in top 5 (%) ↑", "Ranking score, MRR×100 ↑"]),
        xOffset="VERSION:N",
        y=alt.Y("VALUE:Q", title=None),
        color=alt.Color("VERSION:N",
                        scale=alt.Scale(range=["#C9D1DB", GRAY, "#7FC4B6", TEAL]),
                        legend=alt.Legend(title=None, orient="top", columns=4, labelLimit=260)),
        tooltip=["VERSION", "METRIC", "VALUE"]
    ).properties(height=320), width="stretch")
    st.dataframe(score, width="stretch", hide_index=True)
    st.caption("Text sent to the embedding model: 159,740 → 78,999 characters (about half).")

# =================================================================== ACCURACY & SCALE (synthetic)
with tab_scale:
    st.markdown("**1,000 fictional companies with known answers.** We invented the true dates first, had the AI "
                "write each company’s Item 1.05 filing, then ran our exact pipeline and compared its output with the truth. "
                "Synthetic data lives in its own schema and every row is flagged; all findings elsewhere use real SEC filings only.")
    try:
        summ = q("""SELECT section AS SECTION, metric AS METRIC, value AS VALUE, detail AS DETAIL
                    FROM BREACHWATCH.SYNTHETIC.V_SUMMARY ORDER BY sort_order""")
        for section in summ["SECTION"].unique():
            st.markdown(f"**{section}**")
            rows = summ[summ["SECTION"] == section].reset_index(drop=True)
            for start in range(0, len(rows), 4):
                chunk = rows.iloc[start:start + 4]
                cols = st.columns(4)
                for col, r in zip(cols, chunk.itertuples()):
                    col.metric(r.METRIC, r.VALUE)
                    if r.DETAIL:
                        col.caption(r.DETAIL)
    except Exception as e:
        st.error(f"Could not read BREACHWATCH.SYNTHETIC.V_SUMMARY: {e}")

    st.markdown("---")
    st.markdown("**Check any company: truth vs what the AI extracted**")
    try:
        samples = q("""SELECT ticker AS TICKER, company_name AS COMPANY, filing_text AS FILING_TEXT,
                              true_discovery AS TRUE_DISCOVERY, ai_discovery AS AI_DISCOVERY,
                              true_materiality AS TRUE_MATERIALITY, ai_materiality AS AI_MATERIALITY,
                              true_late AS TRUE_LATE, predicted_late AS PREDICTED_LATE, all_correct AS ALL_CORRECT
                       FROM BREACHWATCH.SYNTHETIC.V_SAMPLES ORDER BY ticker""")
        view = st.radio("Show", ["All companies", "Late filers", "Where the pipeline was wrong"], horizontal=True)
        if view == "Late filers":
            samples = samples[samples["TRUE_LATE"] == True]
        elif view == "Where the pipeline was wrong":
            samples = samples[samples["ALL_CORRECT"] == False]
        if samples.empty:
            st.write("No companies in this group.")
        else:
            pick = st.selectbox("Synthetic company", [f"{r.TICKER} · {r.COMPANY}" for r in samples.itertuples()])
            r = samples[samples["TICKER"] == pick.split(" · ")[0]].iloc[0]
            left, right = st.columns([3, 2])
            with left:
                st.markdown("**The filing the AI wrote** (synthetic)")
                with st.container(height=360):
                    st.write(r.FILING_TEXT)
            with right:
                st.markdown("**Truth vs pipeline**")
                def show(v):
                    return "not stated" if v is None or (isinstance(v, float) and pd.isna(v)) or str(v) in ("NaT", "None", "") else str(v)[:10]
                def mark(a, b):
                    return "✅" if show(a) == show(b) else "❌"
                st.dataframe(pd.DataFrame([
                    ["Discovery date", show(r.TRUE_DISCOVERY), show(r.AI_DISCOVERY), mark(r.TRUE_DISCOVERY, r.AI_DISCOVERY)],
                    ["Materiality date", show(r.TRUE_MATERIALITY), show(r.AI_MATERIALITY), mark(r.TRUE_MATERIALITY, r.AI_MATERIALITY)],
                    ["Filed late?", "yes" if r.TRUE_LATE else "no", "yes" if r.PREDICTED_LATE else "no",
                     "✅" if bool(r.TRUE_LATE) == bool(r.PREDICTED_LATE) else "❌"],
                ], columns=["Field", "Truth", "Pipeline", "Match"]), width="stretch", hide_index=True)
    except Exception as e:
        st.error(f"Could not read BREACHWATCH.SYNTHETIC.V_SAMPLES: {e}")
