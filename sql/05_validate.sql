/* ============================================================================
   Travel Insurance BI Reporting  —  05_validate.sql
   ----------------------------------------------------------------------------
   VALIDATE layer: audit.usp_validate_data() runs a battery of data-quality
   rules across the staging and core layers and records one row per rule in
   audit.dq_result (severity INFO / WARN / ERROR, pass/fail, failed-row count).

   This is the control report a BI/data engineer reviews after every load.
   ============================================================================ */

CREATE OR REPLACE PROCEDURE audit.usp_validate_data()
LANGUAGE plpgsql AS $$
DECLARE
    v_run_id BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name) VALUES ('VALIDATE: data quality')
    RETURNING run_id INTO v_run_id;

    -- Rule 1: missing gross premium in source
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'premium_not_null', 'staging.policies_raw', 'WARN',
           COUNT(*), COUNT(*) = 0,
           'Raw rows with NULL gross_premium (dropped by transform)'
    FROM staging.policies_raw WHERE gross_premium IS NULL;

    -- Rule 2: non-numeric premium
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'premium_numeric', 'staging.policies_raw', 'WARN',
           COUNT(*), COUNT(*) = 0, 'Raw premiums that are not numeric (e.g. N/A)'
    FROM staging.policies_raw
    WHERE gross_premium IS NOT NULL AND gross_premium !~ '^-?[0-9,]+(\.[0-9]+)?$';

    -- Rule 3: non-positive premium
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'premium_positive', 'staging.policies_raw', 'ERROR',
           COUNT(*), COUNT(*) = 0, 'Raw premiums <= 0'
    FROM staging.policies_raw
    WHERE gross_premium ~ '^-?[0-9,]+(\.[0-9]+)?$'
      AND REPLACE(gross_premium, ',', '')::NUMERIC <= 0;

    -- Rule 4: duplicate policy numbers in source
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'policy_number_unique', 'staging.policies_raw', 'ERROR',
           COALESCE(SUM(cnt - 1),0), COALESCE(SUM(cnt - 1),0) = 0,
           'Duplicate policy_number values in source (de-duplicated by transform)'
    FROM (SELECT policy_number, COUNT(*) cnt FROM staging.policies_raw
          GROUP BY policy_number HAVING COUNT(*) > 1) d;

    -- Rule 5: reversed / zero-length coverage period
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'coverage_period_valid', 'staging.policies_raw', 'ERROR',
           COUNT(*), COUNT(*) = 0, 'end_date <= start_date'
    FROM staging.policies_raw
    WHERE start_date ~ '^\d{4}-\d{2}-\d{2}$' AND end_date ~ '^\d{4}-\d{2}-\d{2}$'
      AND end_date::DATE <= start_date::DATE;

    -- Rule 6: destination code resolves to a known country
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'destination_known', 'staging.policies_raw', 'WARN',
           COUNT(*), COUNT(*) = 0, 'destination_cc not found in dim_destination'
    FROM staging.policies_raw p
    LEFT JOIN core.dim_destination d ON d.country_code = UPPER(TRIM(p.destination_cc))
    WHERE d.country_code IS NULL;

    -- Rule 7: referential integrity of loaded claims (FK-guaranteed; INFO)
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'claim_policy_fk', 'core.fact_claim', 'INFO',
           COUNT(*), COUNT(*) = 0, 'Claims without a parent policy'
    FROM core.fact_claim c LEFT JOIN core.fact_policy p ON p.policy_key = c.policy_key
    WHERE p.policy_key IS NULL;

    -- Rule 8: paid amount never exceeds incurred
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'paid_le_incurred', 'core.fact_claim', 'ERROR',
           COUNT(*), COUNT(*) = 0, 'paid_amount > claim_amount'
    FROM core.fact_claim WHERE paid_amount > claim_amount;

    -- Rule 9: claim date falls within (or after) policy start
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'claim_within_coverage', 'core.fact_claim', 'WARN',
           COUNT(*), COUNT(*) = 0, 'claim_date before policy start_date'
    FROM core.fact_claim c
    JOIN core.fact_policy p ON p.policy_key = c.policy_key
    WHERE c.claim_date_key < p.start_date_key;

    -- Rule 10: non-negative settlement time
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'settlement_non_negative', 'core.fact_claim', 'ERROR',
           COUNT(*), COUNT(*) = 0, 'reported_date earlier than claim_date'
    FROM core.fact_claim WHERE settlement_days < 0;

    -- Rule 11: load reconciliation (how many raw rows survived) INFO
    INSERT INTO audit.dq_result(run_id, check_name, table_name, severity, failed_rows, passed, detail)
    SELECT v_run_id, 'policy_load_reconciliation', 'core.fact_policy', 'INFO',
           (SELECT COUNT(*) FROM staging.policies_raw) - (SELECT COUNT(*) FROM core.fact_policy),
           TRUE,
           format('%s raw -> %s loaded',
                  (SELECT COUNT(*) FROM staging.policies_raw),
                  (SELECT COUNT(*) FROM core.fact_policy));

    UPDATE audit.etl_run_log
       SET finished_at = now(), status = 'SUCCESS',
           rows_processed = (SELECT COUNT(*) FROM audit.dq_result WHERE run_id = v_run_id),
           message = format('%s checks, %s failed',
                            (SELECT COUNT(*) FROM audit.dq_result WHERE run_id = v_run_id),
                            (SELECT COUNT(*) FROM audit.dq_result WHERE run_id = v_run_id AND NOT passed))
     WHERE run_id = v_run_id;

    RAISE NOTICE 'Validation complete: % checks (% failed)',
        (SELECT COUNT(*) FROM audit.dq_result WHERE run_id = v_run_id),
        (SELECT COUNT(*) FROM audit.dq_result WHERE run_id = v_run_id AND NOT passed);
END; $$;

/* Convenience view: the most recent validation run */
CREATE OR REPLACE VIEW audit.vw_latest_dq AS
SELECT check_name, table_name, severity, failed_rows, passed, detail, checked_at
FROM audit.dq_result
WHERE run_id = (SELECT MAX(run_id) FROM audit.dq_result)
ORDER BY passed, severity DESC, failed_rows DESC;

\echo '05_validate.sql complete: audit.usp_validate_data created.'
