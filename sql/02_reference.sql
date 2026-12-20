/* ============================================================================
   Travel Insurance BI Reporting  —  02_reference.sql
   ----------------------------------------------------------------------------
   Populates the static/reference dimensions that do not come from the source
   extract: dim_date, dim_product, dim_channel, dim_destination.
   dim_customer is populated later from staging during the transform step.
   ============================================================================ */

/* ---- dim_date : one row per day across the reporting horizon --------------- */
INSERT INTO core.dim_date
    (date_key, full_date, year, quarter, month, month_name, month_year,
     day, day_of_week, day_name, is_weekend)
SELECT
    (EXTRACT(YEAR FROM d)*10000 + EXTRACT(MONTH FROM d)*100 + EXTRACT(DAY FROM d))::INT,
    d::DATE,
    EXTRACT(YEAR    FROM d)::INT,
    EXTRACT(QUARTER FROM d)::INT,
    EXTRACT(MONTH   FROM d)::INT,
    TRIM(TO_CHAR(d, 'Month')),
    TO_CHAR(d, 'YYYY-MM'),
    EXTRACT(DAY FROM d)::INT,
    EXTRACT(ISODOW FROM d)::INT,
    TRIM(TO_CHAR(d, 'Day')),
    EXTRACT(ISODOW FROM d)::INT IN (6,7)
FROM generate_series(DATE '2023-01-01', DATE '2027-12-31', INTERVAL '1 day') AS g(d);

/* ---- dim_product : the travel-insurance product catalogue ------------------ */
INSERT INTO core.dim_product (plan_code, plan_name, trip_type, coverage_tier, base_premium) VALUES
    ('STS-B', 'Single Trip Basic',        'Single Trip',       'Basic',    18.00),
    ('STS-S', 'Single Trip Silver',       'Single Trip',       'Silver',   32.00),
    ('STS-G', 'Single Trip Gold',         'Single Trip',       'Gold',     55.00),
    ('AMT-S', 'Annual Multi-Trip Silver', 'Annual Multi-Trip', 'Silver',  119.00),
    ('AMT-G', 'Annual Multi-Trip Gold',   'Annual Multi-Trip', 'Gold',    189.00),
    ('AMT-P', 'Annual Multi-Trip Platinum','Annual Multi-Trip','Platinum',289.00),
    ('BPK-B', 'Backpacker Basic',         'Backpacker',        'Basic',    64.00),
    ('BPK-G', 'Backpacker Gold',          'Backpacker',        'Gold',    132.00);

/* ---- dim_channel : distribution channels ----------------------------------- */
INSERT INTO core.dim_channel (channel_name) VALUES
    ('Website'), ('Mobile App'), ('Broker'), ('Call Centre'), ('Travel Partner');

/* ---- dim_destination : destinations with an underwriting risk tier --------- */
INSERT INTO core.dim_destination (country_code, country_name, region, risk_tier) VALUES
    ('ESP', 'Spain',          'Europe',        'Low'),
    ('FRA', 'France',         'Europe',        'Low'),
    ('ITA', 'Italy',          'Europe',        'Low'),
    ('GRC', 'Greece',         'Europe',        'Low'),
    ('PRT', 'Portugal',       'Europe',        'Low'),
    ('USA', 'United States',  'North America', 'Medium'),
    ('CAN', 'Canada',         'North America', 'Medium'),
    ('ARE', 'UAE',            'Middle East',   'Medium'),
    ('THA', 'Thailand',       'Asia',          'Medium'),
    ('JPN', 'Japan',          'Asia',          'Medium'),
    ('IDN', 'Indonesia',      'Asia',          'Medium'),
    ('MEX', 'Mexico',         'Latin America', 'Medium'),
    ('ZAF', 'South Africa',   'Africa',        'High'),
    ('NPL', 'Nepal',          'Asia',          'High'),
    ('PER', 'Peru',           'Latin America', 'High'),
    ('KEN', 'Kenya',          'Africa',        'High');

\echo '02_reference.sql complete: dim_date, dim_product, dim_channel, dim_destination seeded.'
