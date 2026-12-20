/* ============================================================================
   Travel Insurance BI Reporting  —  04_transform.sql
   ----------------------------------------------------------------------------
   TRANSFORM layer: load the cleaned star schema from STAGING.

     core.usp_transform_customers()  -> core.dim_customer
     core.usp_transform_policies()   -> core.fact_policy
     core.usp_transform_claims()     -> core.fact_claim
     core.usp_run_pipeline(p_count)  -> orchestrates the full ELT run

   Cleansing performed here:
     * safe date casting (bad dates -> row rejected)
     * strip thousands separators, reject non-numeric / null / <=0 premiums
     * trim + upper-case country codes
     * de-duplicate policy numbers (keep first occurrence)
     * surrogate-key lookups against the conformed dimensions
     * derive commission / net premium and policy status
   Rejected rows are counted into audit.etl_run_log; the VALIDATE step
   (06) reports the specific defects.
   ============================================================================ */

/* ---------------------------------------------------------------------------
   core.usp_transform_customers
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE core.usp_transform_customers()
LANGUAGE plpgsql AS $$
DECLARE v_run_id BIGINT; v_rows BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name) VALUES ('TRANSFORM: dim_customer')
    RETURNING run_id INTO v_run_id;

    INSERT INTO core.dim_customer (customer_code, birth_date, age_band, gender, residence_country)
    SELECT customer_code, birth_date,
           CASE
             WHEN age < 31 THEN '18-30'
             WHEN age < 46 THEN '31-45'
             WHEN age < 61 THEN '46-60'
             WHEN age < 76 THEN '61-75'
             ELSE '76+'
           END AS age_band,
           gender, residence_country
    FROM (
        SELECT DISTINCT ON (customer_code)
               customer_code,
               CASE WHEN customer_dob ~ '^\d{4}-\d{2}-\d{2}$' THEN customer_dob::DATE END AS birth_date,
               FLOOR(EXTRACT(YEAR FROM age(DATE '2026-12-19',
                     CASE WHEN customer_dob ~ '^\d{4}-\d{2}-\d{2}$' THEN customer_dob::DATE
                          ELSE DATE '1980-01-01' END)))::INT AS age,
               UPPER(TRIM(customer_gender)) AS gender,
               UPPER(TRIM(residence_cc))    AS residence_country
        FROM staging.policies_raw
        WHERE customer_code IS NOT NULL
        ORDER BY customer_code
    ) s
    ON CONFLICT (customer_code) DO NOTHING;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    UPDATE audit.etl_run_log SET finished_at=now(), rows_processed=v_rows, status='SUCCESS',
           message=format('%s customers loaded', v_rows) WHERE run_id=v_run_id;
    RAISE NOTICE 'dim_customer: % rows', v_rows;
END; $$;

/* ---------------------------------------------------------------------------
   core.usp_transform_policies
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE core.usp_transform_policies()
LANGUAGE plpgsql AS $$
DECLARE v_run_id BIGINT; v_in BIGINT; v_out BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name) VALUES ('TRANSFORM: fact_policy')
    RETURNING run_id INTO v_run_id;

    SELECT COUNT(*) INTO v_in FROM staging.policies_raw;

    INSERT INTO core.fact_policy
        (policy_number, product_key, customer_key, destination_key, channel_key,
         sale_date_key, start_date_key, end_date_key, trip_duration_days,
         sum_insured, gross_premium, commission, net_premium, status)
    WITH clean AS (
        SELECT DISTINCT ON (policy_number)
            policy_number,
            sale_date::DATE  AS sale_dt,
            start_date::DATE AS start_dt,
            end_date::DATE   AS end_dt,
            plan_code,
            channel,
            customer_code,
            UPPER(TRIM(destination_cc)) AS dest_cc,
            REPLACE(sum_insured, ',', '')::NUMERIC   AS sum_insured,
            REPLACE(gross_premium, ',', '')::NUMERIC AS gross_premium
        FROM staging.policies_raw
        WHERE policy_number IS NOT NULL
          AND sale_date  ~ '^\d{4}-\d{2}-\d{2}$'
          AND start_date ~ '^\d{4}-\d{2}-\d{2}$'
          AND end_date   ~ '^\d{4}-\d{2}-\d{2}$'
          AND end_date::DATE > start_date::DATE
          AND gross_premium ~ '^-?[0-9,]+(\.[0-9]+)?$'   -- numeric-looking only
          AND REPLACE(gross_premium, ',', '')::NUMERIC > 0
        ORDER BY policy_number, load_batch
    ),
    comm(channel, rate) AS (
        VALUES ('Website',0.05),('Mobile App',0.05),('Broker',0.18),
               ('Call Centre',0.08),('Travel Partner',0.15)
    )
    SELECT
        c.policy_number,
        pr.product_key, cu.customer_key, de.destination_key, ch.channel_key,
        sd.date_key, st.date_key, en.date_key,
        (c.end_dt - c.start_dt) AS trip_duration_days,
        c.sum_insured,
        c.gross_premium,
        ROUND(c.gross_premium * cm.rate, 2) AS commission,
        ROUND(c.gross_premium * (1 - cm.rate), 2) AS net_premium,
        CASE WHEN (c.policy_number ~ '[0-9]$')
                  AND (('x'||md5(c.policy_number))::bit(8)::INT % 25 = 0) THEN 'CANCELLED'
             WHEN c.end_dt < DATE '2026-12-19' THEN 'EXPIRED'
             ELSE 'ACTIVE' END AS status
    FROM clean c
    JOIN core.dim_product     pr ON pr.plan_code    = c.plan_code
    JOIN core.dim_channel     ch ON ch.channel_name = c.channel
    JOIN core.dim_destination de ON de.country_code = c.dest_cc
    JOIN core.dim_customer    cu ON cu.customer_code = c.customer_code
    JOIN core.dim_date        sd ON sd.full_date = c.sale_dt
    JOIN core.dim_date        st ON st.full_date = c.start_dt
    JOIN core.dim_date        en ON en.full_date = c.end_dt
    JOIN comm cm ON cm.channel = c.channel
    ON CONFLICT (policy_number) DO NOTHING;

    GET DIAGNOSTICS v_out = ROW_COUNT;
    UPDATE audit.etl_run_log SET finished_at=now(), rows_processed=v_out, status='SUCCESS',
           message=format('%s of %s raw rows loaded (%s rejected/duplicate)',
                          v_out, v_in, v_in - v_out) WHERE run_id=v_run_id;
    RAISE NOTICE 'fact_policy: % loaded, % rejected/duplicate', v_out, v_in - v_out;
END; $$;

/* ---------------------------------------------------------------------------
   core.usp_transform_claims
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE core.usp_transform_claims()
LANGUAGE plpgsql AS $$
DECLARE v_run_id BIGINT; v_in BIGINT; v_out BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name) VALUES ('TRANSFORM: fact_claim')
    RETURNING run_id INTO v_run_id;

    SELECT COUNT(*) INTO v_in FROM staging.claims_raw;

    INSERT INTO core.fact_claim
        (claim_number, policy_key, claim_type, claim_date_key, reported_date_key,
         claim_amount, paid_amount, status, settlement_days)
    WITH clean AS (
        SELECT DISTINCT ON (claim_number)
            claim_number, policy_number, claim_type,
            claim_date::DATE    AS claim_dt,
            reported_date::DATE  AS reported_dt,
            claim_amount::NUMERIC AS claim_amount,
            paid_amount::NUMERIC  AS paid_amount,
            claim_status
        FROM staging.claims_raw
        WHERE claim_date    ~ '^\d{4}-\d{2}-\d{2}$'
          AND reported_date ~ '^\d{4}-\d{2}-\d{2}$'
          AND claim_amount  ~ '^[0-9]+(\.[0-9]+)?$'
          AND paid_amount   ~ '^[0-9]+(\.[0-9]+)?$'
        ORDER BY claim_number
    )
    SELECT
        c.claim_number, fp.policy_key, c.claim_type,
        cd.date_key, rd.date_key,
        c.claim_amount,
        LEAST(c.paid_amount, c.claim_amount) AS paid_amount,  -- cap overpay defect
        c.claim_status,
        (c.reported_dt - c.claim_dt) AS settlement_days
    FROM clean c
    JOIN core.fact_policy fp ON fp.policy_number = c.policy_number
    JOIN core.dim_date cd ON cd.full_date = c.claim_dt
    JOIN core.dim_date rd ON rd.full_date = c.reported_dt
    ON CONFLICT (claim_number) DO NOTHING;

    GET DIAGNOSTICS v_out = ROW_COUNT;
    UPDATE audit.etl_run_log SET finished_at=now(), rows_processed=v_out, status='SUCCESS',
           message=format('%s of %s raw claim rows loaded', v_out, v_in) WHERE run_id=v_run_id;
    RAISE NOTICE 'fact_claim: % loaded of % raw', v_out, v_in;
END; $$;

/* ---------------------------------------------------------------------------
   core.usp_run_pipeline  — one call to generate + stage + transform + validate
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE core.usp_run_pipeline(p_count INT DEFAULT 60000)
LANGUAGE plpgsql AS $$
BEGIN
    RAISE NOTICE '=== Pipeline start (target % policies) ===', p_count;

    -- clear core facts/customers for a clean rebuild (dims/reference kept)
    TRUNCATE core.fact_claim, core.fact_policy RESTART IDENTITY;
    DELETE FROM core.dim_customer;

    CALL staging.usp_stage_generate_policies(p_count);
    CALL core.usp_transform_customers();
    CALL core.usp_transform_policies();
    CALL staging.usp_stage_generate_claims();
    CALL core.usp_transform_claims();
    CALL audit.usp_validate_data();

    RAISE NOTICE '=== Pipeline complete ===';
END; $$;

\echo '04_transform.sql complete: transform + pipeline procedures created.'
