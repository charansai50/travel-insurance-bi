#!/usr/bin/env bash
# ============================================================================
#  One-command bootstrap: create a self-contained local PostgreSQL cluster,
#  build the warehouse, run the ELT pipeline + data-quality checks, and export
#  the CSVs that feed Power BI and the HTML dashboard.
#
#  Usage:   ./scripts/setup.sh            (uses defaults below)
#           PGPORT=5544 ./scripts/setup.sh
#
#  Nothing is installed globally and no existing database is touched: the data
#  directory lives in ./.pgdata and the server runs on a non-default port.
# ============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

# --- locate the postgres binaries ------------------------------------------
if [ -d /opt/homebrew/opt/postgresql@16/bin ]; then
  PGBIN=/opt/homebrew/opt/postgresql@16/bin          # Apple-silicon Homebrew
elif [ -d /usr/local/opt/postgresql@16/bin ]; then
  PGBIN=/usr/local/opt/postgresql@16/bin             # Intel Homebrew
elif command -v initdb >/dev/null 2>&1; then
  PGBIN="$(dirname "$(command -v initdb)")"          # on PATH (Linux, etc.)
else
  echo "PostgreSQL 14+ not found. Install it first (e.g. 'brew install postgresql@16')." >&2
  exit 1
fi

PGDATA="$ROOT/.pgdata"
PGPORT="${PGPORT:-5433}"
PGHOST=127.0.0.1
PGUSER=postgres
PGDATABASE=insurance_bi
export LC_ALL=C                                       # avoids a macOS initdb locale crash

echo "==> Using binaries: $PGBIN"
echo "==> Data dir:        $PGDATA   (port $PGPORT)"

# --- init the cluster if needed --------------------------------------------
if [ ! -f "$PGDATA/PG_VERSION" ]; then
  echo "==> initdb"
  "$PGBIN/initdb" -D "$PGDATA" -U "$PGUSER" --auth=trust -E UTF8 >/dev/null
fi

# --- (re)start the server ---------------------------------------------------
"$PGBIN/pg_ctl" -D "$PGDATA" status >/dev/null 2>&1 || \
  "$PGBIN/pg_ctl" -D "$PGDATA" -o "-p $PGPORT -k /tmp" -l "$PGDATA/server.log" start
# wait for readiness
for i in $(seq 1 20); do
  "$PGBIN/pg_isready" -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1 && break
  sleep 0.5
done

# --- create database --------------------------------------------------------
"$PGBIN/psql" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -tc \
  "SELECT 1 FROM pg_database WHERE datname='$PGDATABASE'" | grep -q 1 || \
  "$PGBIN/psql" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -c "CREATE DATABASE $PGDATABASE"

# --- refresh the connection env file ---------------------------------------
cat > "$ROOT/scripts/db.env" <<EOF
export PGBIN=$PGBIN
export PGHOST=$PGHOST
export PGPORT=$PGPORT
export PGUSER=$PGUSER
export PGDATABASE=$PGDATABASE
export LC_ALL=C
EOF

# --- build + run everything -------------------------------------------------
echo "==> Building warehouse and running pipeline ..."
"$PGBIN/psql" -X -P pager=off -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" -q -f sql/99_run_all.sql

# --- export CSVs + rebuild the self-contained dashboard ---------------------
bash "$ROOT/scripts/export_csv.sh"
"$PGBIN/psql" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" -At \
  -f "$ROOT/scripts/build_dashboard_json.sql" > "$ROOT/dashboard/_data.json"
python3 - "$ROOT" <<'PY'
import sys, pathlib
d = pathlib.Path(sys.argv[1]) / "dashboard"
data = (d / "_data.json").read_text().strip()
tpl  = (d / "index.template.html").read_text()
(d / "index.html").write_text(tpl.replace("__DATA__", data))
(d / "_data.json").unlink()
print("  rebuilt dashboard/index.html")
PY

echo ""
echo "============================================================"
echo " Done.  Connect with:"
echo "   source scripts/db.env && \$PGBIN/psql -h \$PGHOST -p \$PGPORT -U \$PGUSER -d \$PGDATABASE"
echo " Open the dashboard:   dashboard/index.html"
echo " Stop the server:      $PGBIN/pg_ctl -D .pgdata stop"
echo "============================================================"
