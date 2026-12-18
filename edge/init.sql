CREATE TABLE IF NOT EXISTS iam (
  ts TIMESTAMP NOT NULL,
  device VARCHAR(16) NOT NULL,
  measurement VARCHAR(16) NOT NULL,
  value DECIMAL(10,4) NOT NULL
);

CREATE INDEX IF NOT EXISTS iam_ts_idx
  ON iam (ts);

CREATE INDEX IF NOT EXISTS iam_device_measurement_ts_idx
  ON iam (device, measurement, ts);

CREATE TABLE IF NOT EXISTS iam_hourly (
  bucket_ts TIMESTAMP NOT NULL,
  device VARCHAR(16) NOT NULL,
  measurement VARCHAR(16) NOT NULL,
  sample_count INTEGER NOT NULL,
  avg_value DECIMAL(10,4) NOT NULL,
  min_value DECIMAL(10,4) NOT NULL,
  max_value DECIMAL(10,4) NOT NULL,
  first_value DECIMAL(10,4),
  last_value DECIMAL(10,4),
  PRIMARY KEY (bucket_ts, device, measurement)
);

CREATE INDEX IF NOT EXISTS iam_hourly_device_measurement_ts_idx
  ON iam_hourly (device, measurement, bucket_ts);

CREATE TABLE IF NOT EXISTS iam_daily (
  bucket_date DATE NOT NULL,
  device VARCHAR(16) NOT NULL,
  measurement VARCHAR(16) NOT NULL,
  sample_count INTEGER NOT NULL,
  avg_value DECIMAL(10,4) NOT NULL,
  min_value DECIMAL(10,4) NOT NULL,
  max_value DECIMAL(10,4) NOT NULL,
  first_value DECIMAL(10,4),
  last_value DECIMAL(10,4),
  PRIMARY KEY (bucket_date, device, measurement)
);

CREATE INDEX IF NOT EXISTS iam_daily_device_measurement_date_idx
  ON iam_daily (device, measurement, bucket_date);

-- ---------------------------------------------------------------------------
-- pg_cron extension (requires shared_preload_libraries = 'pg_cron')
-- ---------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron;

-- ===========================================================================
-- Rollup: iam  ->  iam_hourly
-- Aggregates only *complete* past hours (up to the start of the current hour).
-- Uses UPSERT so it is fully idempotent.
-- ===========================================================================
CREATE OR REPLACE FUNCTION rollup_iam_to_hourly() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v_cutoff TIMESTAMP := date_trunc('hour', now());   -- start of current hour
BEGIN
  INSERT INTO iam_hourly (
    bucket_ts, device, measurement,
    sample_count, avg_value, min_value, max_value, first_value, last_value
  )
  SELECT
    date_trunc('hour', ts)  AS bucket_ts,
    device,
    measurement,
    count(*)                AS sample_count,
    avg(value)              AS avg_value,
    min(value)              AS min_value,
    max(value)              AS max_value,
    (array_agg(value ORDER BY ts ASC ))[1] AS first_value,
    (array_agg(value ORDER BY ts DESC))[1] AS last_value
  FROM iam
  WHERE ts < v_cutoff                         -- only complete hours
  GROUP BY date_trunc('hour', ts), device, measurement
  ON CONFLICT (bucket_ts, device, measurement) DO UPDATE SET
    sample_count = EXCLUDED.sample_count,
    avg_value    = EXCLUDED.avg_value,
    min_value    = EXCLUDED.min_value,
    max_value    = EXCLUDED.max_value,
    first_value  = EXCLUDED.first_value,
    last_value   = EXCLUDED.last_value;
END;
$$;

-- ===========================================================================
-- Rollup: iam_hourly  ->  iam_daily
-- Aggregates only *complete* past days (up to the start of today).
-- avg_value is weighted by sample_count so partial-hour buckets are correct.
-- ===========================================================================
CREATE OR REPLACE FUNCTION rollup_hourly_to_daily() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v_cutoff DATE := current_date;              -- start of today
BEGIN
  INSERT INTO iam_daily (
    bucket_date, device, measurement,
    sample_count, avg_value, min_value, max_value, first_value, last_value
  )
  SELECT
    bucket_ts::date                                            AS bucket_date,
    device,
    measurement,
    sum(sample_count)                                          AS sample_count,
    -- weighted average: Σ(avg_value * sample_count) / Σ(sample_count)
    sum(avg_value * sample_count) / sum(sample_count)          AS avg_value,
    min(min_value)                                             AS min_value,
    max(max_value)                                             AS max_value,
    (array_agg(first_value ORDER BY bucket_ts ASC ))[1]        AS first_value,
    (array_agg(last_value  ORDER BY bucket_ts DESC))[1]        AS last_value
  FROM iam_hourly
  WHERE bucket_ts::date < v_cutoff            -- only complete days
  GROUP BY bucket_ts::date, device, measurement
  ON CONFLICT (bucket_date, device, measurement) DO UPDATE SET
    sample_count = EXCLUDED.sample_count,
    avg_value    = EXCLUDED.avg_value,
    min_value    = EXCLUDED.min_value,
    max_value    = EXCLUDED.max_value,
    first_value  = EXCLUDED.first_value,
    last_value   = EXCLUDED.last_value;
END;
$$;

-- ===========================================================================
-- Retention: delete raw iam rows older than 30 days,
--            but only where a matching hourly aggregate already exists.
-- ===========================================================================
CREATE OR REPLACE FUNCTION purge_raw_iam() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v_cutoff TIMESTAMP := now() - INTERVAL '30 days';
BEGIN
  DELETE FROM iam r
  WHERE r.ts < v_cutoff
    AND EXISTS (
      SELECT 1 FROM iam_hourly h
      WHERE h.bucket_ts = date_trunc('hour', r.ts)
        AND h.device       = r.device
        AND h.measurement  = r.measurement
    );
END;
$$;

-- ===========================================================================
-- Retention: delete hourly rows older than 18 months,
--            but only where a matching daily aggregate already exists.
-- Daily rows are kept forever.
-- ===========================================================================
CREATE OR REPLACE FUNCTION purge_hourly_iam() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v_cutoff TIMESTAMP := now() - INTERVAL '18 months';
BEGIN
  DELETE FROM iam_hourly h
  WHERE h.bucket_ts < v_cutoff
    AND EXISTS (
      SELECT 1 FROM iam_daily d
      WHERE d.bucket_date  = h.bucket_ts::date
        AND d.device       = h.device
        AND d.measurement  = h.measurement
    );
END;
$$;

-- ===========================================================================
-- pg_cron jobs — scheduled daily at 02:15 UTC
-- Order: hourly rollup -> daily rollup -> purge raw -> purge hourly
-- Using cron.schedule(job_name, ...) so re-running this script is idempotent:
-- if the job name already exists the call updates it in place.
-- ===========================================================================

-- 1) Rollup raw -> hourly  (02:15)
SELECT cron.schedule(
  'rollup-iam-to-hourly',
  '15 2 * * *',
  $$SELECT rollup_iam_to_hourly()$$
);

-- 2) Rollup hourly -> daily (02:20, gives step 1 time to finish)
SELECT cron.schedule(
  'rollup-hourly-to-daily',
  '20 2 * * *',
  $$SELECT rollup_hourly_to_daily()$$
);

-- 3) Purge raw rows > 30 days (02:30)
SELECT cron.schedule(
  'purge-raw-iam',
  '30 2 * * *',
  $$SELECT purge_raw_iam()$$
);

-- 4) Purge hourly rows > 18 months (02:35)
SELECT cron.schedule(
  'purge-hourly-iam',
  '35 2 * * *',
  $$SELECT purge_hourly_iam()$$
);

