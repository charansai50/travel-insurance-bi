/* ============================================================================
   Travel Insurance BI Reporting  —  99_run_all.sql
   ----------------------------------------------------------------------------
   Build the entire warehouse from an empty database, generate the dataset,
   run the ELT pipeline and the data-quality checks, then print a summary.

   Usage:
       psql -d insurance_bi -f sql/99_run_all.sql
   (run from the project root so the \i relative paths resolve)
   ============================================================================ */
\set ON_ERROR_STOP on
\pset pager off
\timing off

\echo '>>> 01 schema'
\i sql/01_schema.sql
\echo '>>> 02 reference data'
\i sql/02_reference.sql
\echo '>>> 03 data generators'
\i sql/03_generate_data.sql
\echo '>>> 04 transform procedures'
\i sql/04_transform.sql
\echo '>>> 05 validation procedure'
\i sql/05_validate.sql
\echo '>>> 06 report objects'
\i sql/06_report.sql

\echo '>>> Running ELT pipeline ...'
CALL core.usp_run_pipeline(60000);

\echo ''
\echo '================  HEADLINE KPIs  ================'
SELECT * FROM report.vw_kpi_overview;

\echo ''
\echo '================  DATA-QUALITY (latest run)  ================'
SELECT * FROM audit.vw_latest_dq;

\echo ''
\echo '================  LOSS RATIO (last 6 months of data)  ================'
SELECT * FROM report.vw_loss_ratio_monthly ORDER BY month_year DESC LIMIT 6;
