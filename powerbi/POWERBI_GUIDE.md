# Power BI build guide — Travel Insurance BI

This guide turns the PostgreSQL warehouse into a Power BI report. Everything the
model needs is already shaped as a clean star schema, so the Power BI work is
connect → relate → add measures → lay out visuals.

> On macOS the Power BI Desktop app isn't available, so the repo ships a live
> HTML dashboard (`dashboard/index.html`) that renders the same analytics from
> the same reporting views. Build the `.pbix` below on a Windows machine when you
> need the native file; the data model and DAX are identical.

---

## 1. Get the data

**Option A — direct connection (recommended).** Home ▸ Get data ▸ *PostgreSQL
database*.

| Field | Value |
|-------|-------|
| Server | `localhost:5433` (or your host) |
| Database | `insurance_bi` |
| Data Connectivity | Import |

In the Navigator, tick these objects:

- Dimensions: `core.dim_date`, `core.dim_product`, `core.dim_channel`,
  `core.dim_destination`, `core.dim_customer`
- Facts: `core.fact_policy`, `core.fact_claim`

You can also import the `report.vw_*` views directly if you'd rather bind visuals
to pre-aggregated queries (good for very large models or DirectQuery).

**Option B — CSV import.** Use the files in `../exports/` (produced by
`scripts/export_csv.sh`). Get data ▸ Text/CSV, import the seven `dim_*` / `fact_*`
files. Identical model, no database required — handy for sharing the `.pbix`.

---

## 2. Model (relationships)

Build this star schema in **Model view**. All joins are single-direction,
many-to-one from fact to dimension.

```
                 dim_product ─┐
                 dim_channel ─┤
             dim_destination ─┼─<  fact_policy  >─┐
                dim_customer ─┘        │          │
                                       │          └─< fact_claim
                 dim_date ─────────────┘                │
                    ▲                                    │
                    └──────── (claim_date_key) ──────────┘
```

| From (fact) | To (dim) | Cardinality | Active? |
|-------------|----------|-------------|---------|
| `fact_policy[product_key]` | `dim_product[product_key]` | * : 1 | Yes |
| `fact_policy[channel_key]` | `dim_channel[channel_key]` | * : 1 | Yes |
| `fact_policy[destination_key]` | `dim_destination[destination_key]` | * : 1 | Yes |
| `fact_policy[customer_key]` | `dim_customer[customer_key]` | * : 1 | Yes |
| `fact_policy[sale_date_key]` | `dim_date[date_key]` | * : 1 | **Yes (active)** |
| `fact_claim[policy_key]` | `fact_policy[policy_key]` | * : 1 | Yes |
| `fact_claim[claim_date_key]` | `dim_date[date_key]` | * : 1 | **No (inactive)** |

`dim_date` plays a **role-playing dimension**: the policy *sale* date is the
active link; the *claim* date is inactive and activated inside the claim measures
with `USERELATIONSHIP` (see `measures.dax`). This lets one date slicer drive both
"premium by sale month" and "claims by claim month" correctly.

Mark `dim_date` as a date table: Table tools ▸ *Mark as date table* ▸
`full_date`.

---

## 3. Measures

Create a blank table `_Measures` (Home ▸ Enter data ▸ name it `_Measures`) and add
every measure from [`measures.dax`](measures.dax). The headline ones:

- **Gross Written Premium**, **Net Written Premium**, **Policies Sold**
- **Claims Paid**, **Claim Count**, **Avg Claim Paid**
- **Loss Ratio %** = `DIVIDE([Claims Paid],[Gross Written Premium])`
- **Claim Frequency %**, **Avg Settlement Days**
- Time intelligence: **GWP YTD**, **GWP YoY %**, **Loss Ratio PY**

Set formatting: premium measures → Currency; `% ` measures → Percentage, 1–2 dp.

---

## 4. Suggested report pages

**Page 1 — Executive overview**
- KPI cards: Gross Written Premium, Policies Sold, Loss Ratio %, Claim Frequency %
- Column chart: Gross Written Premium by `dim_date[month_year]` (seasonality)
- Line chart: Loss Ratio % by month with a 70% target constant line
- Bar: Loss Ratio % by `dim_destination[risk_tier]` (conditional-formatted)
- Slicers: `dim_date[year]`, `dim_product[trip_type]`, `dim_destination[region]`

**Page 2 — Claims analysis**
- Bar: Claims Paid by `fact_claim[claim_type]`
- Matrix: claim_type × status with Claim Count and Claims Paid
- Card: Avg Settlement Days; Scatter: Avg Premium vs Loss Ratio % by product

**Page 3 — Product & distribution**
- Table: product profitability (Policies, GWP, Claims Paid, Loss Ratio %) with
  the `Loss Ratio Colour` measure driving conditional formatting
- Donut: GWP share by `dim_channel[channel_name]`

**Page 4 — Daily operations report**
- Use the parameterised retrieval function `report.fn_daily_report(date)` as a
  native query, or a table bound to `report.vw_sales_daily` with a date slicer.

---

## 5. Daily / monthly refresh

The warehouse rebuilds with a single call:

```sql
CALL core.usp_run_pipeline(60000);   -- regenerate + stage + transform + validate
```

In production you'd schedule that (cron / pgAgent / Airflow) and then trigger a
Power BI dataset refresh. The `audit.etl_run_log` and `audit.dq_result` tables
give you the lineage and data-quality status for each run.

---

## Appendix — PostgreSQL ↔ MSSQL (T-SQL) stored-procedure mapping

The job brief lists *"PostgreSQL / MSSQL"*. This project is built on PostgreSQL;
the patterns map directly to SQL Server. Key differences:

| Concept | PostgreSQL (this repo) | MSSQL / T-SQL equivalent |
|---------|------------------------|--------------------------|
| Action procedure | `CREATE PROCEDURE ... LANGUAGE plpgsql` + `CALL` | `CREATE PROCEDURE ... AS BEGIN ... END` + `EXEC` |
| Result-set "stored proc" | `CREATE FUNCTION ... RETURNS TABLE` | `CREATE PROCEDURE` with a trailing `SELECT`, or an inline TVF |
| Identity key | `GENERATED ALWAYS AS IDENTITY` | `IDENTITY(1,1)` |
| Row count | `GET DIAGNOSTICS v = ROW_COUNT` | `SET @v = @@ROWCOUNT` |
| String to date guard | `col ~ '^\d{4}-\d{2}-\d{2}$'` | `TRY_CONVERT(date, col) IS NOT NULL` |
| Upsert / skip dupes | `INSERT ... ON CONFLICT DO NOTHING` | `MERGE`, or `WHERE NOT EXISTS (...)` |
| Generate series | `generate_series(...)` | a numbers/tally table or recursive CTE |

For example, the retrieval function `report.fn_loss_ratio(start, end)` becomes a
T-SQL stored procedure:

```sql
CREATE PROCEDURE report.usp_get_loss_ratio @p_start DATE, @p_end DATE AS
BEGIN
    SET NOCOUNT ON;
    WITH prem AS (
        SELECT d.month_year, SUM(f.gross_premium) AS gwp
        FROM core.fact_policy f
        JOIN core.dim_date d ON d.date_key = f.sale_date_key
        WHERE d.full_date BETWEEN @p_start AND @p_end
        GROUP BY d.month_year ),
    clm AS (
        SELECT d.month_year, SUM(c.paid_amount) AS paid, COUNT(*) AS cnt
        FROM core.fact_claim c
        JOIN core.dim_date d ON d.date_key = c.claim_date_key
        WHERE d.full_date BETWEEN @p_start AND @p_end
        GROUP BY d.month_year )
    SELECT COALESCE(prem.month_year, clm.month_year) AS month_year,
           prem.gwp, clm.paid, clm.cnt,
           100.0 * clm.paid / NULLIF(prem.gwp,0) AS loss_ratio_pct
    FROM prem FULL OUTER JOIN clm ON prem.month_year = clm.month_year
    ORDER BY 1;
END;
```
