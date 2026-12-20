# Travel Insurance BI Reporting — SQL, Stored Procedures & Power BI

An end-to-end business-intelligence project on a **synthetic travel-insurance book**:
a PostgreSQL data warehouse that **stages, transforms, validates and retrieves**
policy and claims data through stored procedures and views, with a Power BI build
guide and a **live dashboard** (policies sold, claims, loss ratio, daily/monthly
reporting) layered on top.

> Built to demonstrate the core of an insurance BI/Data role: *"write and maintain
> SQL queries and stored procedures to stage, transform, validate and retrieve
> data, and build BI reports and dashboards."*

![Dashboard overview](docs/dashboard-overview.png)
![Dashboard analytics](docs/dashboard-analytics.png)

---

## What this demonstrates

| Job requirement | Where it lives |
|-----------------|----------------|
| SQL queries & **stored procedures** to **stage** data | `staging.usp_stage_generate_policies`, `..._claims` → `sql/03_generate_data.sql` |
| ...to **transform** data | `core.usp_transform_customers / _policies / _claims` → `sql/04_transform.sql` |
| ...to **validate** data | `audit.usp_validate_data` (11 DQ rules) → `sql/05_validate.sql` |
| ...to **retrieve** data | `report.fn_daily_report / _monthly_summary / _loss_ratio / _claims_by_type` → `sql/06_report.sql` |
| **BI reports / dashboards** | Power BI guide + DAX (`powerbi/`) and a live HTML dashboard (`dashboard/`) |
| Insurance domain | policies, premiums, claims, **loss ratio**, risk tiers, settlement |
| Data modelling | Kimball **star schema** (5 dimensions, 2 fact tables) |
| Data quality / observability | `audit.etl_run_log` + `audit.dq_result` lineage tables |

## Headline numbers (from the generated run)

- **~59,500 policies** and **~6,400 claims** over 36 months (Jan 2023 – Dec 2025)
- **£8.0M** gross written premium · **56.8%** blended loss ratio · **10.7%** claim frequency
- Loss-ratio gradient by destination risk: **Low 42% → Medium 61% → High 74%**
- A real finding surfaced by the model: **Single Trip Basic runs a 262% loss ratio** —
  cheap, high-volume policies are badly underpriced relative to medical claims.

---

## Architecture

```
  ┌─────────────┐   stage      ┌─────────────┐  transform   ┌──────────────┐  retrieve  ┌───────────┐
  │   source    │─────────────▶│   staging   │─────────────▶│    core      │───────────▶│  report   │
  │ (generated) │  usp_stage_* │ *_raw (text)│ usp_transform│ star schema  │  views +   │ views +   │
  └─────────────┘              └─────────────┘   _*          │ dims + facts │  fn_*      │ fn_*      │
                                     │                        └──────────────┘            └───────────┘
                                     │  validate                     │                          │
                                     ▼  usp_validate_data            ▼                          ▼
                               ┌──────────────────────────────────────────┐          Power BI / HTML
                               │  audit: etl_run_log + dq_result (lineage) │           dashboard
                               └──────────────────────────────────────────┘
```

Four schemas: **`staging`** (raw landing, all text — models a dirty extract),
**`core`** (clean conformed star schema), **`report`** (BI-facing views + table-valued
retrieval procedures), **`audit`** (ETL run log + data-quality results).

### Star schema

```
  dim_product ─┐
  dim_channel ─┤
dim_destination┼─< fact_policy >─< fact_claim
 dim_customer ─┘        │                │
  dim_date ────────────┘ (sale date)     └─ (claim date, role-playing)
```

---

## Quickstart

**Prerequisites:** PostgreSQL 14+ (`brew install postgresql@16` on macOS). Nothing
is installed globally and no existing database is touched — a throwaway cluster is
created under `./.pgdata` on port 5433.

```bash
./scripts/setup.sh
```

That single command initialises the cluster, builds the warehouse, generates the
dataset, runs the ELT pipeline + data-quality checks, exports the CSVs and rebuilds
the dashboard. Then:

```bash
open dashboard/index.html        # live dashboard (self-contained, works offline)
```

Connect with psql to explore:

```bash
source scripts/db.env
"$PGBIN/psql" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE"
```

Rebuild the whole book at any time from inside the database:

```sql
CALL core.usp_run_pipeline(60000);   -- generate + stage + transform + validate
SELECT * FROM report.vw_kpi_overview;
SELECT * FROM audit.vw_latest_dq;    -- data-quality control report
```

Call the parameterised retrieval procedures:

```sql
SELECT * FROM report.fn_loss_ratio('2024-01-01','2024-12-31');
SELECT * FROM report.fn_monthly_summary(2025, 7);
SELECT * FROM report.fn_daily_report('2025-07-15');
SELECT * FROM report.fn_claims_by_type('2023-01-01','2025-12-31');
```

---

## Project structure

```
insurance-bi-reporting/
├── README.md
├── sql/
│   ├── 01_schema.sql         schemas, dimensions, fact tables, audit tables
│   ├── 02_reference.sql      dim_date + product/channel/destination reference data
│   ├── 03_generate_data.sql  STAGE  — synthetic data generators (with injected defects)
│   ├── 04_transform.sql      TRANSFORM — staging → clean star schema + pipeline orchestrator
│   ├── 05_validate.sql       VALIDATE — 11 data-quality rules → audit.dq_result
│   ├── 06_report.sql         RETRIEVE — BI views + table-valued retrieval procedures
│   └── 99_run_all.sql        master build script
├── powerbi/
│   ├── POWERBI_GUIDE.md       connect, model, measures, report pages, T-SQL mapping
│   └── measures.dax           all DAX measures (loss ratio, time intelligence, …)
├── dashboard/
│   ├── index.html             live, self-contained BI dashboard
│   └── index.template.html    template rebuilt from the DB by setup.sh
├── exports/                   CSV extracts of the star schema + report views (for Power BI)
├── scripts/
│   ├── setup.sh               one-command bootstrap
│   ├── export_csv.sh          export star schema + views to exports/
│   ├── build_dashboard_json.sql
│   └── db.env                 connection settings
└── docs/                      dashboard screenshots
```

---

## The ELT pipeline in detail

**Stage.** `usp_stage_generate_policies` builds a realistic raw extract set-based in
SQL: seasonal sales (summer/December peaks), year-on-year growth, premiums that
scale with coverage tier, destination risk and trip length. It deliberately injects
~2% defects — blank/`N/A`/negative premiums, comma-formatted numbers, whitespace in
country codes, duplicate policy numbers — so the validate step has real issues to
report. `usp_stage_generate_claims` derives claims whose frequency and severity vary
by risk tier and claim type.

**Transform.** `usp_transform_*` cleanse and load the star schema: safe date casting
(bad dates rejected), thousands-separator stripping, non-numeric/≤0 premium rejection,
`DISTINCT ON` de-duplication, surrogate-key lookups against the conformed dimensions,
and derived measures (commission, net premium, policy status). Rejected/duplicate row
counts are written to `audit.etl_run_log`.

**Validate.** `usp_validate_data` evaluates 11 rules across staging and core
(null/non-numeric/non-positive premium, duplicate keys, reversed coverage periods,
unknown destinations, orphan claims, paid > incurred, out-of-coverage claims, negative
settlement, load reconciliation) and records each in `audit.dq_result` with a severity
and pass/fail. `audit.vw_latest_dq` is the control report for the latest run.

**Retrieve.** `report.vw_*` views and `report.fn_*` table-valued procedures expose the
BI surface. Loss ratio is reported on a written/period basis:
`loss_ratio = paid claims in period ÷ gross written premium in period`.

> **PostgreSQL vs MSSQL:** the brief lists "PostgreSQL/MSSQL". This is built on
> PostgreSQL (free, fully runnable on macOS/Linux so every procedure is executed and
> verified). Action ETL uses `CREATE PROCEDURE … CALL`; result-set retrieval uses
> `CREATE FUNCTION … RETURNS TABLE` — the PostgreSQL idiom for a result-set stored
> procedure. `powerbi/POWERBI_GUIDE.md` includes the T-SQL `CREATE PROCEDURE` mapping.

---

## Notes

- **Synthetic data only** — generated in-database with `random()`; there are no real
  policyholders. Numbers vary slightly on each `setup.sh` run.
- The `.pgdata/` cluster is a local build artifact and is git-ignored. The
  `exports/*.csv` are committed so the Power BI model (Option B) can be built
  without running the database.
