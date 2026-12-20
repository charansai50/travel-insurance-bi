#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# Export the star schema + report views to exports/ as CSV for Power BI import.
# ----------------------------------------------------------------------------
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
source "$HERE/scripts/db.env"
OUT="$HERE/exports"
mkdir -p "$OUT"
PSQL="$PGBIN/psql -h $PGHOST -p $PGPORT -U $PGUSER -d $PGDATABASE -q"

copy () {  # copy <relation> <filename>
  $PSQL -c "\copy ($1) TO '$OUT/$2' WITH (FORMAT csv, HEADER true)"
  echo "  exported $2"
}

echo "Exporting star schema -> $OUT"
copy "SELECT * FROM core.dim_date"        dim_date.csv
copy "SELECT * FROM core.dim_product"     dim_product.csv
copy "SELECT * FROM core.dim_channel"     dim_channel.csv
copy "SELECT * FROM core.dim_destination" dim_destination.csv
copy "SELECT * FROM core.dim_customer"    dim_customer.csv
copy "SELECT * FROM core.fact_policy"     fact_policy.csv
copy "SELECT * FROM core.fact_claim"      fact_claim.csv

echo "Exporting report views"
copy "SELECT * FROM report.vw_sales_monthly"        rpt_sales_monthly.csv
copy "SELECT * FROM report.vw_loss_ratio_monthly"   rpt_loss_ratio_monthly.csv
copy "SELECT * FROM report.vw_claims_by_type"       rpt_claims_by_type.csv
copy "SELECT * FROM report.vw_sales_by_product"     rpt_sales_by_product.csv
copy "SELECT * FROM report.vw_sales_by_destination" rpt_sales_by_destination.csv
copy "SELECT * FROM report.vw_sales_by_channel"     rpt_sales_by_channel.csv
copy "SELECT * FROM audit.vw_latest_dq"             rpt_data_quality.csv

echo "Done."
