-- Builds the aggregated JSON that powers dashboard/index.html.
-- Piped through scripts to produce dashboard/data.js (window.DASHBOARD_DATA = ...).
SELECT json_build_object(
  'generated_at', to_char(now(),'YYYY-MM-DD'),
  'kpi', (SELECT row_to_json(k) FROM report.vw_kpi_overview k),
  'sales_monthly', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT month_year, policies_sold, gross_premium, net_premium
        FROM report.vw_sales_monthly ORDER BY month_year) t),
  'loss_ratio_monthly', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT month_year, gross_written_premium, claims_paid, claim_count, loss_ratio_pct
        FROM report.vw_loss_ratio_monthly
        WHERE gross_written_premium > 0 ORDER BY month_year) t),
  'claims_by_type', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT claim_type, claim_count, incurred, paid, avg_paid, avg_settlement_days, declined
        FROM report.vw_claims_by_type) t),
  'by_product', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT plan_name, trip_type, coverage_tier, policies_sold, gross_premium, claims_paid, loss_ratio_pct
        FROM report.vw_sales_by_product) t),
  'by_destination', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT country_name, region, risk_tier, policies_sold, gross_premium, claims, claims_paid, loss_ratio_pct
        FROM report.vw_sales_by_destination) t),
  'by_channel', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT channel_name, policies_sold, gross_premium, commission, avg_premium
        FROM report.vw_sales_by_channel) t),
  'risk_tier', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT risk_tier, sum(policies_sold) policies, round(sum(gross_premium)) gwp,
               round(sum(claims_paid)) paid,
               round(100.0*sum(claims_paid)/nullif(sum(gross_premium),0),1) loss_ratio_pct
        FROM report.vw_sales_by_destination GROUP BY risk_tier
        ORDER BY CASE risk_tier WHEN 'Low' THEN 1 WHEN 'Medium' THEN 2 ELSE 3 END) t),
  'data_quality', (SELECT json_agg(row_to_json(t)) FROM (
        SELECT check_name, table_name, severity, failed_rows, passed, detail
        FROM audit.vw_latest_dq) t)
);
