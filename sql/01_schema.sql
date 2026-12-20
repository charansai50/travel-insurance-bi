/* ============================================================================
   Travel Insurance BI Reporting  —  01_schema.sql
   ----------------------------------------------------------------------------
   Creates the four logical layers of the warehouse:

     staging  : raw landing zone (mimics a messy source extract, all text)
     core     : cleaned star schema (conformed dimensions + fact tables)
     report   : analytical views + table-valued retrieval functions
     audit    : ETL run log + data-quality results

   Target: PostgreSQL 14+   (uses CREATE PROCEDURE / CALL, introduced in PG11)
   Run order: 01 -> 02 -> 03 -> 04 -> 05 -> 06, or just run 99_run_all.sql
   ============================================================================ */

-- Idempotent reset so the whole project can be rebuilt from scratch.
DROP SCHEMA IF EXISTS report  CASCADE;
DROP SCHEMA IF EXISTS core    CASCADE;
DROP SCHEMA IF EXISTS staging CASCADE;
DROP SCHEMA IF EXISTS audit   CASCADE;

CREATE SCHEMA staging;
CREATE SCHEMA core;
CREATE SCHEMA report;
CREATE SCHEMA audit;

COMMENT ON SCHEMA staging IS 'Raw landing zone - untyped extracts before cleaning';
COMMENT ON SCHEMA core    IS 'Cleaned, conformed star schema (dimensions + facts)';
COMMENT ON SCHEMA report  IS 'BI-facing views and table-valued retrieval procedures';
COMMENT ON SCHEMA audit   IS 'ETL run log and data-quality check results';

/* ---------------------------------------------------------------------------
   AUDIT LAYER
   --------------------------------------------------------------------------- */

CREATE TABLE audit.etl_run_log (
    run_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    process_name   TEXT        NOT NULL,
    started_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at    TIMESTAMPTZ,
    rows_processed BIGINT      DEFAULT 0,
    status         TEXT        NOT NULL DEFAULT 'RUNNING'   -- RUNNING | SUCCESS | FAILED
                   CHECK (status IN ('RUNNING','SUCCESS','FAILED')),
    message        TEXT
);
COMMENT ON TABLE audit.etl_run_log IS 'One row per stored-procedure execution for lineage/observability';

CREATE TABLE audit.dq_result (
    dq_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id       BIGINT REFERENCES audit.etl_run_log(run_id),
    check_name   TEXT        NOT NULL,
    table_name   TEXT        NOT NULL,
    severity     TEXT        NOT NULL CHECK (severity IN ('INFO','WARN','ERROR')),
    failed_rows  BIGINT      NOT NULL DEFAULT 0,
    passed       BOOLEAN     NOT NULL,
    detail       TEXT,
    checked_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE audit.dq_result IS 'Result of each data-quality rule evaluated by audit.usp_validate_data';

/* ---------------------------------------------------------------------------
   STAGING LAYER  (deliberately all-text + nullable to model a dirty extract)
   --------------------------------------------------------------------------- */

CREATE TABLE staging.policies_raw (
    policy_number   TEXT,
    sale_date       TEXT,
    start_date      TEXT,
    end_date        TEXT,
    plan_code       TEXT,
    channel         TEXT,
    customer_code   TEXT,
    customer_dob    TEXT,
    customer_gender TEXT,
    residence_cc    TEXT,   -- ISO-ish country code, sometimes dirty
    destination_cc  TEXT,
    sum_insured     TEXT,
    gross_premium   TEXT,
    load_batch      TEXT
);

CREATE TABLE staging.claims_raw (
    claim_number  TEXT,
    policy_number TEXT,
    claim_type    TEXT,
    claim_date    TEXT,
    reported_date TEXT,
    claim_amount  TEXT,
    paid_amount   TEXT,
    claim_status  TEXT,
    load_batch    TEXT
);

/* ---------------------------------------------------------------------------
   CORE LAYER  —  DIMENSIONS
   --------------------------------------------------------------------------- */

CREATE TABLE core.dim_date (
    date_key     INT  PRIMARY KEY,              -- yyyymmdd
    full_date    DATE NOT NULL UNIQUE,
    year         INT  NOT NULL,
    quarter      INT  NOT NULL,
    month        INT  NOT NULL,
    month_name   TEXT NOT NULL,
    month_year   TEXT NOT NULL,                 -- '2024-03'
    day          INT  NOT NULL,
    day_of_week  INT  NOT NULL,                 -- 1=Mon .. 7=Sun
    day_name     TEXT NOT NULL,
    is_weekend   BOOLEAN NOT NULL
);

CREATE TABLE core.dim_product (
    product_key    INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    plan_code      TEXT NOT NULL UNIQUE,
    plan_name      TEXT NOT NULL,
    trip_type      TEXT NOT NULL,     -- 'Single Trip' | 'Annual Multi-Trip' | 'Backpacker'
    coverage_tier  TEXT NOT NULL,     -- 'Basic' | 'Silver' | 'Gold' | 'Platinum'
    base_premium   NUMERIC(10,2) NOT NULL
);

CREATE TABLE core.dim_channel (
    channel_key  INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    channel_name TEXT NOT NULL UNIQUE
);

CREATE TABLE core.dim_destination (
    destination_key INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    country_code    TEXT NOT NULL UNIQUE,
    country_name    TEXT NOT NULL,
    region          TEXT NOT NULL,
    risk_tier       TEXT NOT NULL      -- 'Low' | 'Medium' | 'High'
);

CREATE TABLE core.dim_customer (
    customer_key      INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_code     TEXT NOT NULL UNIQUE,
    birth_date        DATE,
    age_band          TEXT,            -- '18-30','31-45','46-60','61-75','76+'
    gender            TEXT,
    residence_country TEXT
);

/* ---------------------------------------------------------------------------
   CORE LAYER  —  FACTS
   --------------------------------------------------------------------------- */

CREATE TABLE core.fact_policy (
    policy_key        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    policy_number     TEXT NOT NULL UNIQUE,
    product_key       INT  NOT NULL REFERENCES core.dim_product(product_key),
    customer_key      INT  NOT NULL REFERENCES core.dim_customer(customer_key),
    destination_key   INT  NOT NULL REFERENCES core.dim_destination(destination_key),
    channel_key       INT  NOT NULL REFERENCES core.dim_channel(channel_key),
    sale_date_key     INT  NOT NULL REFERENCES core.dim_date(date_key),
    start_date_key    INT  NOT NULL REFERENCES core.dim_date(date_key),
    end_date_key      INT  NOT NULL REFERENCES core.dim_date(date_key),
    trip_duration_days INT NOT NULL,
    sum_insured       NUMERIC(12,2) NOT NULL,
    gross_premium     NUMERIC(10,2) NOT NULL,
    commission        NUMERIC(10,2) NOT NULL,
    net_premium       NUMERIC(10,2) NOT NULL,
    status            TEXT NOT NULL DEFAULT 'ACTIVE'   -- ACTIVE | CANCELLED | EXPIRED
);

CREATE INDEX ix_fact_policy_sale_date   ON core.fact_policy(sale_date_key);
CREATE INDEX ix_fact_policy_product     ON core.fact_policy(product_key);
CREATE INDEX ix_fact_policy_destination ON core.fact_policy(destination_key);

CREATE TABLE core.fact_claim (
    claim_key        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    claim_number     TEXT NOT NULL UNIQUE,
    policy_key       BIGINT NOT NULL REFERENCES core.fact_policy(policy_key),
    claim_type       TEXT NOT NULL,    -- Medical | Trip Cancellation | Baggage | Travel Delay | Repatriation
    claim_date_key   INT  NOT NULL REFERENCES core.dim_date(date_key),
    reported_date_key INT NOT NULL REFERENCES core.dim_date(date_key),
    claim_amount     NUMERIC(12,2) NOT NULL,
    paid_amount      NUMERIC(12,2) NOT NULL,
    status           TEXT NOT NULL,    -- OPEN | APPROVED | PAID | DECLINED
    settlement_days  INT
);

CREATE INDEX ix_fact_claim_policy     ON core.fact_claim(policy_key);
CREATE INDEX ix_fact_claim_claim_date ON core.fact_claim(claim_date_key);
CREATE INDEX ix_fact_claim_type       ON core.fact_claim(claim_type);

\echo '01_schema.sql complete: schemas staging/core/report/audit created.'
