/* ============================================================================
   Travel Insurance BI Reporting  —  06_report.sql
   ----------------------------------------------------------------------------
   RETRIEVE layer: the BI-facing surface.

     Views (for direct import / DirectQuery by Power BI):
       report.vw_kpi_overview          headline KPIs (single row)
       report.vw_sales_daily           policies & premium by sale date
       report.vw_sales_monthly         policies & premium by month
       report.vw_loss_ratio_monthly    GWP vs paid claims & loss ratio by month
       report.vw_claims_by_type        claim mix & severity by type
       report.vw_sales_by_product      performance by product
       report.vw_sales_by_destination  performance by destination / risk tier
       report.vw_sales_by_channel      performance by distribution channel

     Table-valued retrieval procedures (parameterised; the PostgreSQL
     equivalent of a result-set stored procedure — see powerbi/POWERBI_GUIDE.md
     for the T-SQL CREATE PROCEDURE mapping):
       report.fn_daily_report(date)
       report.fn_monthly_summary(year, month)
       report.fn_loss_ratio(start_date, end_date)
       report.fn_claims_by_type(start_date, end_date)

   Loss ratio is reported on a written/period basis:
       loss_ratio = paid claims in period / gross written premium in period.
   ============================================================================ */

/* ----------------------------- KPI overview -------------------------------- */
CREATE OR REPLACE VIEW report.vw_kpi_overview AS
WITH p AS (
    SELECT COUNT(*) policies,
           SUM(gross_premium) gwp,
           SUM(net_premium)   nwp,
           AVG(gross_premium) avg_premium,
           COUNT(*) FILTER (WHERE status='ACTIVE')    active_policies,
           COUNT(*) FILTER (WHERE status='CANCELLED') cancelled_policies
    FROM core.fact_policy
),
c AS (
    SELECT COUNT(*) claims,
           SUM(paid_amount)  paid_claims,
           SUM(claim_amount) incurred_claims
    FROM core.fact_claim
)
SELECT p.policies,
       p.active_policies,
       p.cancelled_policies,
       ROUND(p.gwp,2)  AS gross_written_premium,
       ROUND(p.nwp,2)  AS net_written_premium,
       ROUND(p.avg_premium,2) AS avg_premium,
       c.claims,
       ROUND(c.paid_claims,2) AS claims_paid,
       ROUND(100.0 * c.claims / NULLIF(p.policies,0), 2) AS claim_frequency_pct,
       ROUND(100.0 * c.paid_claims / NULLIF(p.gwp,0), 2)  AS loss_ratio_pct
FROM p, c;

/* ----------------------------- sales daily --------------------------------- */
CREATE OR REPLACE VIEW report.vw_sales_daily AS
SELECT d.full_date,
       d.month_year,
       COUNT(*)              AS policies_sold,
       ROUND(SUM(f.gross_premium),2) AS gross_premium,
       ROUND(SUM(f.net_premium),2)   AS net_premium
FROM core.fact_policy f
JOIN core.dim_date d ON d.date_key = f.sale_date_key
GROUP BY d.full_date, d.month_year
ORDER BY d.full_date;

/* ----------------------------- sales monthly ------------------------------- */
CREATE OR REPLACE VIEW report.vw_sales_monthly AS
SELECT d.year, d.month, d.month_year,
       MIN(d.month_name) AS month_name,
       COUNT(*)          AS policies_sold,
       ROUND(SUM(f.gross_premium),2) AS gross_premium,
       ROUND(SUM(f.net_premium),2)   AS net_premium,
       ROUND(AVG(f.gross_premium),2) AS avg_premium
FROM core.fact_policy f
JOIN core.dim_date d ON d.date_key = f.sale_date_key
GROUP BY d.year, d.month, d.month_year
ORDER BY d.year, d.month;

/* ----------------------- loss ratio by month ------------------------------- */
CREATE OR REPLACE VIEW report.vw_loss_ratio_monthly AS
WITH prem AS (
    SELECT d.month_year, SUM(f.gross_premium) gwp
    FROM core.fact_policy f JOIN core.dim_date d ON d.date_key = f.sale_date_key
    GROUP BY d.month_year
),
clm AS (
    SELECT d.month_year,
           SUM(c.paid_amount)  paid,
           COUNT(*)            claims
    FROM core.fact_claim c JOIN core.dim_date d ON d.date_key = c.claim_date_key
    GROUP BY d.month_year
)
SELECT COALESCE(prem.month_year, clm.month_year) AS month_year,
       ROUND(COALESCE(prem.gwp,0),2)   AS gross_written_premium,
       ROUND(COALESCE(clm.paid,0),2)   AS claims_paid,
       COALESCE(clm.claims,0)          AS claim_count,
       ROUND(100.0 * COALESCE(clm.paid,0) / NULLIF(prem.gwp,0), 2) AS loss_ratio_pct
FROM prem FULL OUTER JOIN clm USING (month_year)
ORDER BY month_year;

/* ----------------------- claims by type ------------------------------------ */
CREATE OR REPLACE VIEW report.vw_claims_by_type AS
SELECT claim_type,
       COUNT(*)                         AS claim_count,
       ROUND(SUM(claim_amount),2)       AS incurred,
       ROUND(SUM(paid_amount),2)        AS paid,
       ROUND(AVG(paid_amount),2)        AS avg_paid,
       ROUND(AVG(settlement_days),1)    AS avg_settlement_days,
       COUNT(*) FILTER (WHERE status='DECLINED') AS declined
FROM core.fact_claim
GROUP BY claim_type
ORDER BY paid DESC;

/* ----------------------- sales by product ---------------------------------- */
CREATE OR REPLACE VIEW report.vw_sales_by_product AS
SELECT pr.plan_code, pr.plan_name, pr.trip_type, pr.coverage_tier,
       COUNT(*)                        AS policies_sold,
       ROUND(SUM(f.gross_premium),2)   AS gross_premium,
       ROUND(SUM(f.net_premium),2)     AS net_premium,
       COALESCE(cl.claims,0)           AS claims,
       ROUND(COALESCE(cl.paid,0),2)    AS claims_paid,
       ROUND(100.0*COALESCE(cl.paid,0)/NULLIF(SUM(f.gross_premium),0),2) AS loss_ratio_pct
FROM core.fact_policy f
JOIN core.dim_product pr ON pr.product_key = f.product_key
LEFT JOIN (
    SELECT p.product_key, COUNT(*) claims, SUM(c.paid_amount) paid
    FROM core.fact_claim c JOIN core.fact_policy p ON p.policy_key = c.policy_key
    GROUP BY p.product_key
) cl ON cl.product_key = f.product_key
GROUP BY pr.plan_code, pr.plan_name, pr.trip_type, pr.coverage_tier, cl.claims, cl.paid
ORDER BY gross_premium DESC;

/* ----------------------- sales by destination ------------------------------ */
CREATE OR REPLACE VIEW report.vw_sales_by_destination AS
SELECT de.country_name, de.region, de.risk_tier,
       COUNT(*)                        AS policies_sold,
       ROUND(SUM(f.gross_premium),2)   AS gross_premium,
       COALESCE(cl.claims,0)           AS claims,
       ROUND(COALESCE(cl.paid,0),2)    AS claims_paid,
       ROUND(100.0*COALESCE(cl.paid,0)/NULLIF(SUM(f.gross_premium),0),2) AS loss_ratio_pct
FROM core.fact_policy f
JOIN core.dim_destination de ON de.destination_key = f.destination_key
LEFT JOIN (
    SELECT p.destination_key, COUNT(*) claims, SUM(c.paid_amount) paid
    FROM core.fact_claim c JOIN core.fact_policy p ON p.policy_key = c.policy_key
    GROUP BY p.destination_key
) cl ON cl.destination_key = f.destination_key
GROUP BY de.country_name, de.region, de.risk_tier, cl.claims, cl.paid
ORDER BY gross_premium DESC;

/* ----------------------- sales by channel ---------------------------------- */
CREATE OR REPLACE VIEW report.vw_sales_by_channel AS
SELECT ch.channel_name,
       COUNT(*)                        AS policies_sold,
       ROUND(SUM(f.gross_premium),2)   AS gross_premium,
       ROUND(SUM(f.commission),2)      AS commission,
       ROUND(AVG(f.gross_premium),2)   AS avg_premium
FROM core.fact_policy f
JOIN core.dim_channel ch ON ch.channel_key = f.channel_key
GROUP BY ch.channel_name
ORDER BY gross_premium DESC;

/* ===========================================================================
   TABLE-VALUED RETRIEVAL PROCEDURES  (parameterised result sets)
   =========================================================================== */

/* Daily operational report for a single trading day */
CREATE OR REPLACE FUNCTION report.fn_daily_report(p_date DATE)
RETURNS TABLE (
    sale_date DATE, policies_sold BIGINT, gross_premium NUMERIC,
    net_premium NUMERIC, avg_premium NUMERIC,
    claims_reported BIGINT, claims_paid NUMERIC
) LANGUAGE sql STABLE AS $$
    SELECT p_date,
           COUNT(*),
           ROUND(SUM(f.gross_premium),2),
           ROUND(SUM(f.net_premium),2),
           ROUND(AVG(f.gross_premium),2),
           (SELECT COUNT(*) FROM core.fact_claim c
             JOIN core.dim_date d ON d.date_key=c.claim_date_key WHERE d.full_date=p_date),
           (SELECT ROUND(COALESCE(SUM(c.paid_amount),0),2) FROM core.fact_claim c
             JOIN core.dim_date d ON d.date_key=c.claim_date_key WHERE d.full_date=p_date)
    FROM core.fact_policy f
    JOIN core.dim_date d ON d.date_key = f.sale_date_key
    WHERE d.full_date = p_date;
$$;

/* Monthly summary (sales + claims + loss ratio) for a given year/month */
CREATE OR REPLACE FUNCTION report.fn_monthly_summary(p_year INT, p_month INT)
RETURNS TABLE (
    month_year TEXT, policies_sold BIGINT, gross_written_premium NUMERIC,
    net_written_premium NUMERIC, claim_count BIGINT, claims_paid NUMERIC,
    loss_ratio_pct NUMERIC
) LANGUAGE sql STABLE AS $$
    WITH p AS (
        SELECT d.month_year, COUNT(*) pol, SUM(f.gross_premium) gwp, SUM(f.net_premium) nwp
        FROM core.fact_policy f JOIN core.dim_date d ON d.date_key=f.sale_date_key
        WHERE d.year=p_year AND d.month=p_month GROUP BY d.month_year
    ),
    c AS (
        SELECT d.month_year, COUNT(*) cnt, SUM(cl.paid_amount) paid
        FROM core.fact_claim cl JOIN core.dim_date d ON d.date_key=cl.claim_date_key
        WHERE d.year=p_year AND d.month=p_month GROUP BY d.month_year
    )
    SELECT COALESCE(p.month_year, c.month_year, format('%s-%s',p_year,LPAD(p_month::text,2,'0'))),
           COALESCE(p.pol,0), ROUND(COALESCE(p.gwp,0),2), ROUND(COALESCE(p.nwp,0),2),
           COALESCE(c.cnt,0), ROUND(COALESCE(c.paid,0),2),
           ROUND(100.0*COALESCE(c.paid,0)/NULLIF(p.gwp,0),2)
    FROM p FULL OUTER JOIN c USING (month_year);
$$;

/* Loss ratio time series between two dates (by month) */
CREATE OR REPLACE FUNCTION report.fn_loss_ratio(p_start DATE, p_end DATE)
RETURNS TABLE (
    month_year TEXT, gross_written_premium NUMERIC,
    claims_paid NUMERIC, claim_count BIGINT, loss_ratio_pct NUMERIC
) LANGUAGE sql STABLE AS $$
    WITH prem AS (
        SELECT d.month_year, SUM(f.gross_premium) gwp
        FROM core.fact_policy f JOIN core.dim_date d ON d.date_key=f.sale_date_key
        WHERE d.full_date BETWEEN p_start AND p_end GROUP BY d.month_year
    ),
    clm AS (
        SELECT d.month_year, SUM(c.paid_amount) paid, COUNT(*) cnt
        FROM core.fact_claim c JOIN core.dim_date d ON d.date_key=c.claim_date_key
        WHERE d.full_date BETWEEN p_start AND p_end GROUP BY d.month_year
    )
    SELECT COALESCE(prem.month_year, clm.month_year),
           ROUND(COALESCE(prem.gwp,0),2), ROUND(COALESCE(clm.paid,0),2),
           COALESCE(clm.cnt,0),
           ROUND(100.0*COALESCE(clm.paid,0)/NULLIF(prem.gwp,0),2)
    FROM prem FULL OUTER JOIN clm USING (month_year)
    ORDER BY 1;
$$;

/* Claims mix & severity by type over a date range */
CREATE OR REPLACE FUNCTION report.fn_claims_by_type(p_start DATE, p_end DATE)
RETURNS TABLE (
    claim_type TEXT, claim_count BIGINT, incurred NUMERIC,
    paid NUMERIC, avg_paid NUMERIC, avg_settlement_days NUMERIC
) LANGUAGE sql STABLE AS $$
    SELECT c.claim_type, COUNT(*),
           ROUND(SUM(c.claim_amount),2), ROUND(SUM(c.paid_amount),2),
           ROUND(AVG(c.paid_amount),2), ROUND(AVG(c.settlement_days),1)
    FROM core.fact_claim c JOIN core.dim_date d ON d.date_key=c.claim_date_key
    WHERE d.full_date BETWEEN p_start AND p_end
    GROUP BY c.claim_type ORDER BY 4 DESC;
$$;

\echo '06_report.sql complete: views + retrieval functions created.'
