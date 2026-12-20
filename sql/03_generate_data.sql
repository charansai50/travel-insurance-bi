/* ============================================================================
   Travel Insurance BI Reporting  —  03_generate_data.sql
   ----------------------------------------------------------------------------
   Synthetic source-data generators. These procedures populate the STAGING
   layer only, mimicking a raw extract from an operational policy-admin system.

     staging.usp_stage_generate_policies(p_count)  -> staging.policies_raw
     staging.usp_stage_generate_claims()           -> staging.claims_raw

   The data is deliberately realistic:
     * seasonal sales (summer + December peaks) with year-on-year growth
     * premium scales with coverage tier, destination risk and trip length
     * claim frequency/severity vary by destination risk and claim type
   ~2% of rows carry intentional defects (blank premiums, comma-formatted
   numbers, bad country codes, reversed dates, duplicates) so that the
   downstream VALIDATE step has real issues to report.
   ============================================================================ */

/* ---------------------------------------------------------------------------
   PROCEDURE: staging.usp_stage_generate_policies
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE staging.usp_stage_generate_policies(p_count INT DEFAULT 60000)
LANGUAGE plpgsql AS $$
DECLARE
    v_run_id  BIGINT;
    v_rows    BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name, message)
    VALUES ('STAGE: generate policies', format('target rows = %s', p_count))
    RETURNING run_id INTO v_run_id;

    TRUNCATE staging.policies_raw;

    INSERT INTO staging.policies_raw
        (policy_number, sale_date, start_date, end_date, plan_code, channel,
         customer_code, customer_dob, customer_gender, residence_cc,
         destination_cc, sum_insured, gross_premium, load_batch)
    WITH
    /* --- weighted pick tables (ranges tile [0,1) so exactly one matches) --- */
    plan_pick(lo, hi, code, base, trip_type, tier) AS (
        VALUES
        (0.00,0.22,'STS-B', 18.00,'Single Trip',      'Basic'),
        (0.22,0.40,'STS-S', 32.00,'Single Trip',      'Silver'),
        (0.40,0.52,'STS-G', 55.00,'Single Trip',      'Gold'),
        (0.52,0.68,'AMT-S',119.00,'Annual Multi-Trip','Silver'),
        (0.68,0.82,'AMT-G',189.00,'Annual Multi-Trip','Gold'),
        (0.82,0.90,'AMT-P',289.00,'Annual Multi-Trip','Platinum'),
        (0.90,0.96,'BPK-B', 64.00,'Backpacker',       'Basic'),
        (0.96,1.00,'BPK-G',132.00,'Backpacker',       'Gold')
    ),
    chan_pick(lo, hi, name) AS (
        VALUES
        (0.00,0.42,'Website'),(0.42,0.64,'Mobile App'),(0.64,0.80,'Broker'),
        (0.80,0.92,'Call Centre'),(0.92,1.00,'Travel Partner')
    ),
    dest_pick(lo, hi, cc, risk_mult) AS (
        VALUES
        (0.00,0.12,'ESP',1.0),(0.12,0.22,'FRA',1.0),(0.22,0.31,'ITA',1.0),
        (0.31,0.38,'GRC',1.0),(0.38,0.44,'PRT',1.0),(0.44,0.56,'USA',1.4),
        (0.56,0.62,'CAN',1.4),(0.62,0.67,'ARE',1.4),(0.67,0.75,'THA',1.4),
        (0.75,0.81,'JPN',1.4),(0.81,0.85,'IDN',1.4),(0.85,0.90,'MEX',1.4),
        (0.90,0.93,'ZAF',2.1),(0.93,0.96,'NPL',2.1),(0.96,0.98,'PER',2.1),
        (0.98,1.00,'KEN',2.1)
    ),
    /* --- over-generate candidate sale dates, then accept by seasonal weight - */
    candidates AS (
        SELECT (DATE '2023-01-01' + ((random()*1094)::INT) * INTERVAL '1 day')::DATE AS sdate,
               random() AS keep
        FROM generate_series(1, p_count*3)
    ),
    accepted AS (
        SELECT sdate,
               ROW_NUMBER() OVER (ORDER BY random()) AS seq   -- random subset across full horizon
        FROM candidates c
        WHERE c.keep <
            /* seasonal factor */
            (CASE EXTRACT(MONTH FROM c.sdate)::INT
                WHEN 1 THEN 0.45 WHEN 2 THEN 0.45 WHEN 3 THEN 0.60 WHEN 4 THEN 0.70
                WHEN 5 THEN 0.80 WHEN 6 THEN 0.95 WHEN 7 THEN 1.00 WHEN 8 THEN 0.95
                WHEN 9 THEN 0.70 WHEN 10 THEN 0.65 WHEN 11 THEN 0.60 ELSE 0.85 END)
            /* year-on-year growth factor */
          * (CASE EXTRACT(YEAR FROM c.sdate)::INT
                WHEN 2023 THEN 0.82 WHEN 2024 THEN 1.00 ELSE 1.15 END)
    ),
    base AS (
        SELECT * FROM accepted WHERE seq <= p_count
    ),
    draws AS (
        SELECT b.seq, b.sdate,
               random() AS r_plan, random() AS r_chan, random() AS r_dest,
               random() AS r_prem, random() AS r_dirty,
               (1 + (random()*59)::INT)                    AS lag_days,
               (1 + (random()* (p_count*0.7)::INT))::INT   AS cust_n
        FROM base b
    )
    SELECT
        /* policy_number (a few duplicated below via the dirty branch) */
        'POL' || EXTRACT(YEAR FROM d.sdate)::TEXT || LPAD(d.seq::TEXT, 7, '0'),
        TO_CHAR(d.sdate, 'YYYY-MM-DD'),
        /* start_date = sale + lag */
        TO_CHAR(d.sdate + d.lag_days, 'YYYY-MM-DD') AS start_date,
        /* end_date = start + trip duration (annual = 365) */
        TO_CHAR(
            d.sdate + d.lag_days +
            CASE pp.trip_type
                WHEN 'Single Trip' THEN (3 + (random()*18)::INT)
                WHEN 'Backpacker'  THEN (21 + (random()*99)::INT)
                ELSE 365
            END, 'YYYY-MM-DD') AS end_date,
        pp.code,
        cp.name,
        'CUST' || LPAD(d.cust_n::TEXT, 6, '0'),
        /* deterministic DOB per customer so attributes stay consistent */
        TO_CHAR(DATE '1948-01-01' + ((d.cust_n*7919) % 23725), 'YYYY-MM-DD'),
        CASE WHEN d.cust_n % 100 < 48 THEN 'F'
             WHEN d.cust_n % 100 < 97 THEN 'M' ELSE 'U' END,
        /* residence: mostly GBR, sometimes dirtied below */
        CASE WHEN d.r_dirty < 0.006 THEN ' gbr '          -- whitespace + case defect
             WHEN d.cust_n % 37 = 0  THEN 'IRL'
             WHEN d.cust_n % 53 = 0  THEN 'USA'
             ELSE 'GBR' END,
        dp.cc,
        /* sum_insured by tier, with comma-formatted defect injected */
        CASE WHEN d.r_dirty >= 0.006 AND d.r_dirty < 0.010
             THEN TO_CHAR(
                    CASE pp.tier WHEN 'Basic' THEN 1000000 WHEN 'Silver' THEN 2000000
                                 WHEN 'Gold' THEN 5000000 ELSE 10000000 END,
                    'FM99,999,999')                         -- '2,000,000' defect
             ELSE (CASE pp.tier WHEN 'Basic' THEN 1000000 WHEN 'Silver' THEN 2000000
                                WHEN 'Gold' THEN 5000000 ELSE 10000000 END)::TEXT
        END,
        /* gross_premium = base * risk * duration factor * jitter, with defects */
        CASE
            WHEN d.r_dirty < 0.004 THEN NULL                          -- missing premium
            WHEN d.r_dirty >= 0.010 AND d.r_dirty < 0.013 THEN 'N/A'  -- junk text
            WHEN d.r_dirty >= 0.013 AND d.r_dirty < 0.015 THEN '-12.50' -- negative
            ELSE TO_CHAR(ROUND((
                     pp.base
                   * dp.risk_mult
                   * (CASE pp.trip_type WHEN 'Annual Multi-Trip' THEN 1.0
                                        ELSE 1.0 + (random()*0.6) END)
                   * (0.90 + d.r_prem*0.25)
                 )::NUMERIC, 2), 'FM999990.00')
        END,
        'BATCH_' || TO_CHAR(now(), 'YYYYMMDD')
    FROM draws d
    JOIN plan_pick pp ON d.r_plan >= pp.lo AND d.r_plan < pp.hi
    JOIN chan_pick cp ON d.r_chan >= cp.lo AND d.r_chan < cp.hi
    JOIN dest_pick dp ON d.r_dest >= dp.lo AND d.r_dest < dp.hi;

    /* inject a handful of duplicate policy numbers (another DQ target) */
    INSERT INTO staging.policies_raw
    SELECT * FROM staging.policies_raw
    ORDER BY policy_number
    LIMIT 15;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    SELECT COUNT(*) INTO v_rows FROM staging.policies_raw;

    UPDATE audit.etl_run_log
       SET finished_at = now(), rows_processed = v_rows, status = 'SUCCESS',
           message = format('%s raw policy rows generated', v_rows)
     WHERE run_id = v_run_id;

    RAISE NOTICE 'Generated % raw policy rows.', v_rows;
END;
$$;

/* ---------------------------------------------------------------------------
   PROCEDURE: staging.usp_stage_generate_claims
   Derives claims from the (parseable) raw policies. Frequency and severity
   depend on destination risk tier and claim type.
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE staging.usp_stage_generate_claims()
LANGUAGE plpgsql AS $$
DECLARE
    v_run_id BIGINT;
    v_rows   BIGINT;
BEGIN
    INSERT INTO audit.etl_run_log(process_name, message)
    VALUES ('STAGE: generate claims', 'deriving claims from staging.policies_raw')
    RETURNING run_id INTO v_run_id;

    TRUNCATE staging.claims_raw;

    INSERT INTO staging.claims_raw
        (claim_number, policy_number, claim_type, claim_date, reported_date,
         claim_amount, paid_amount, claim_status, load_batch)
    WITH parsed AS (
        SELECT p.policy_number,
               p.start_date::DATE AS sdt,
               p.end_date::DATE   AS edt,
               d.risk_tier
        FROM staging.policies_raw p
        JOIN core.dim_destination d ON d.country_code = p.destination_cc
        WHERE p.start_date ~ '^\d{4}-\d{2}-\d{2}$'
          AND p.end_date   ~ '^\d{4}-\d{2}-\d{2}$'
          AND p.end_date::DATE > p.start_date::DATE
    ),
    freq AS (
        SELECT parsed.*,
               CASE risk_tier WHEN 'Low' THEN 0.06 WHEN 'Medium' THEN 0.11 ELSE 0.20 END AS p_claim
        FROM parsed
    ),
    counted AS (
        SELECT f.*,
               CASE WHEN random() < f.p_claim
                    THEN CASE WHEN random() < 0.12 THEN 2 ELSE 1 END
                    ELSE 0 END AS n_claims
        FROM freq f
    ),
    expanded AS (
        SELECT c.policy_number, c.sdt, c.edt,
               ROW_NUMBER() OVER (ORDER BY c.policy_number, g) AS rn,
               random() AS r_type, random() AS r_when, random() AS r_sev,
               random() AS r_stat, random() AS r_lag, random() AS r_dirty
        FROM counted c
        CROSS JOIN LATERAL generate_series(1, c.n_claims) AS g
        WHERE c.n_claims > 0
    ),
    typed AS (
        SELECT e.*,
            CASE WHEN r_type < 0.45 THEN 'Medical'
                 WHEN r_type < 0.65 THEN 'Trip Cancellation'
                 WHEN r_type < 0.80 THEN 'Baggage'
                 WHEN r_type < 0.92 THEN 'Travel Delay'
                 ELSE 'Repatriation' END AS claim_type,
            /* severity base by type; exponential tail via -ln(1-u) */
            ROUND((
                CASE WHEN r_type < 0.45 THEN 1000   -- Medical
                     WHEN r_type < 0.65 THEN  530   -- Trip Cancellation
                     WHEN r_type < 0.80 THEN  225   -- Baggage
                     WHEN r_type < 0.92 THEN  115   -- Travel Delay
                     ELSE 5250 END                  -- Repatriation
                * (-LN(1 - r_sev*0.999))
            )::NUMERIC, 2) AS claim_amount,
            (e.sdt + (random() * GREATEST((e.edt - e.sdt),1))::INT)::DATE AS claim_date
        FROM expanded e
    )
    SELECT
        'CLM' || LPAD(t.rn::TEXT, 8, '0'),
        t.policy_number,
        t.claim_type,
        TO_CHAR(t.claim_date, 'YYYY-MM-DD'),
        TO_CHAR(t.claim_date + (t.r_lag*14)::INT, 'YYYY-MM-DD'),
        t.claim_amount::TEXT,
        /* paid depends on status; small defect: a few paid > incurred */
        CASE
            WHEN t.r_stat < 0.70 THEN ROUND((t.claim_amount * (0.70 + random()*0.30))::NUMERIC, 2)::TEXT
            WHEN t.r_stat < 0.82 THEN ROUND(t.claim_amount, 2)::TEXT
            WHEN t.r_dirty < 0.004 THEN ROUND(t.claim_amount * 1.15, 2)::TEXT  -- overpay defect
            ELSE '0.00'
        END,
        CASE WHEN t.r_stat < 0.70 THEN 'PAID'
             WHEN t.r_stat < 0.82 THEN 'APPROVED'
             WHEN t.r_stat < 0.92 THEN 'OPEN'
             ELSE 'DECLINED' END,
        'BATCH_' || TO_CHAR(now(), 'YYYYMMDD')
    FROM typed t;

    SELECT COUNT(*) INTO v_rows FROM staging.claims_raw;

    UPDATE audit.etl_run_log
       SET finished_at = now(), rows_processed = v_rows, status = 'SUCCESS',
           message = format('%s raw claim rows generated', v_rows)
     WHERE run_id = v_run_id;

    RAISE NOTICE 'Generated % raw claim rows.', v_rows;
END;
$$;

\echo '03_generate_data.sql complete: staging data generators created.'
