-- migrate:up

-- A target with no profile is not identified: the collector probes it (its
-- endpoint's probe in the polling config) and reads none of its registers.
ALTER TABLE registry.target_versions ALTER COLUMN profile DROP NOT NULL;

COMMENT ON COLUMN registry.target_versions.profile IS 'The profile the unit is polled under, or NULL while it is not identified: the collector then probes it and reads no registers.';

-- An endpoint's meters are its profiled targets, and its probe the unit IDs
-- of those without a profile, left out when there are none.
-- contract: central/test/collector_config.sql
CREATE OR REPLACE FUNCTION registry.collector_config(collector text) RETURNS jsonb
    LANGUAGE sql STABLE
    AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'schema_version', 1,
    'copy_window',
      (SELECT jsonb_build_object('start', to_char(w.start_time, 'HH24:MI'),
                                 'end', to_char(w.end_time, 'HH24:MI'))
       FROM registry.copy_window_history w
       WHERE w.collector_id = collector AND w.period @> now()),
    'endpoints', coalesce(jsonb_agg(x.endpoint ORDER BY x.host COLLATE "C", x.port), '[]')))
  FROM (
    SELECT e.host, e.port, jsonb_build_object(
             'host', e.host, 'port', e.port, 'framing', e.framing,
             'max_timeouts', e.max_timeouts,
             'polled_by_other_system', e.polled_by_other_system,
             'timeout_ms', e.timeout_ms, 'retries', e.retries,
             'busy_backoff_ms', e.busy_backoff_ms,
             'reconnect_backoff_ms', jsonb_build_object('min', e.reconnect_backoff_min_ms,
                                                        'max', e.reconnect_backoff_max_ms),
             'interval_ms', e.interval_ms,
             'retry_ms', e.retry_ms,
             'copy', e.copy,
             'meters', coalesce(
               (SELECT jsonb_agg(jsonb_build_object('unit_id', g.unit_id, 'serial', m.serial,
                                                    'profile', g.profile,
                                                    'interval_ms', g.interval_ms,
                                                    'retry_ms', g.retry_ms)
                                 ORDER BY g.unit_id)
                FROM registry.target_history g
                LEFT JOIN registry.meter_history m
                  ON (m.endpoint_id, m.unit_id) = (g.endpoint_id, g.unit_id)
                 AND m.in_service AND m.period @> now()
                WHERE g.endpoint_id = e.endpoint_id AND g.in_service AND g.period @> now()
                  AND g.profile IS NOT NULL),
               '[]'),
             'probe',
               (SELECT jsonb_agg(g.unit_id ORDER BY g.unit_id)
                FROM registry.target_history g
                WHERE g.endpoint_id = e.endpoint_id AND g.in_service AND g.period @> now()
                  AND g.profile IS NULL)) AS endpoint
    FROM registry.endpoint_history e
    WHERE e.collector_id = collector AND e.in_service AND e.period @> now()
  ) x
$$;

CREATE TYPE store.identity_check AS ENUM ('product_code', 'serial', 'energy_unit');

-- Where a profile version reads a meter's identity: its identity section,
-- one row per check. accept: the product codes it polls, for product_code
-- only. Immutable with its version.
-- contract: central/test/profiles.sql
CREATE TABLE store.profile_identity (
  profile text NOT NULL,
  version bigint NOT NULL,
  identity_check store.identity_check NOT NULL,
  register_table store.register_table NOT NULL,
  address integer NOT NULL CHECK (address BETWEEN 0 AND 65535),
  count smallint NOT NULL CHECK (count BETWEEN 1 AND 125),
  accept text[],
  PRIMARY KEY (profile, version, identity_check),
  FOREIGN KEY (profile, version) REFERENCES store.profile_versions (profile, version),
  CONSTRAINT profile_identity_accept
    CHECK ((identity_check = 'product_code') = (accept IS NOT NULL AND cardinality(accept) > 0))
);

-- A profile file's identity section as catalog rows, at its version; an
-- energy unit is one register.
CREATE FUNCTION store.profile_document_identity(document jsonb, version bigint) RETURNS SETOF store.profile_identity
    LANGUAGE sql IMMUTABLE
    AS $$
  SELECT document ->> 'profile', version, i.key::store.identity_check,
         (i.value ->> 'table')::store.register_table, (i.value ->> 'address')::integer,
         CASE WHEN i.key = 'energy_unit' THEN 1 ELSE (i.value ->> 'count')::smallint END,
         CASE WHEN i.key = 'product_code'
              THEN ARRAY(SELECT jsonb_array_elements_text(i.value -> 'accept')) END
  FROM jsonb_each(coalesce(document -> 'identity', '{}')) i
$$;

-- Load one profile file's version into the catalog, as the owner: its
-- registers, its identity reads, and its stored quantities where it has a
-- stored section. A version already loaded is left as it is when the file
-- names the same registers, identity reads and stored quantities with the
-- same decode, table, address or parameter, unit and kind, and refused
-- (22023) otherwise; one loaded without its identity gets it. A stored
-- section must list a quantity in each store it names. Returns 'new' or
-- 'already loaded'. Run by bin/load-profiles.
-- contract: central/test/profiles.sql
CREATE OR REPLACE FUNCTION admin.load_profile(document jsonb) RETURNS text
    LANGUAGE plpgsql
    AS $$
DECLARE
  p text := document ->> 'profile';
  v bigint;
  empty_store text;
  differing text;
BEGIN
  IF jsonb_typeof(document -> 'version') IS DISTINCT FROM 'number'
     OR (document -> 'version')::numeric <> trunc((document -> 'version')::numeric) THEN
    RAISE SQLSTATE '22023' USING MESSAGE = format('profile %s: version must be an integer', p);
  END IF;
  IF jsonb_typeof(document -> 'registers') IS DISTINCT FROM 'array'
     OR jsonb_array_length(document -> 'registers') = 0 THEN
    RAISE SQLSTATE '22023' USING MESSAGE = format('profile %s: registers must be a non-empty list', p);
  END IF;
  IF document ? 'stored' THEN
    SELECT string_agg(s.key, ', ' ORDER BY s.key) INTO empty_store
    FROM jsonb_each(document -> 'stored') s
    WHERE coalesce(jsonb_array_length(CASE WHEN jsonb_typeof(
            s.value -> CASE WHEN s.key = 'load_survey' THEN 'parameters' ELSE 'registers' END)
            = 'array' THEN s.value -> CASE WHEN s.key = 'load_survey' THEN 'parameters'
                                         ELSE 'registers' END END), 0) = 0;
    IF empty_store IS NOT NULL THEN
      RAISE SQLSTATE '22023' USING
        MESSAGE = format('profile %s: stored %s must list its quantities', p, empty_store);
    END IF;
  END IF;
  v := (document -> 'version')::numeric;

  IF NOT EXISTS (SELECT FROM store.profile_versions WHERE profile = p AND version = v) THEN
    INSERT INTO store.profile_versions (profile, version) VALUES (p, v);
    INSERT INTO store.profile_registers SELECT * FROM store.profile_document_registers(document, v);
    INSERT INTO store.profile_stored SELECT * FROM store.profile_document_stored(document, v);
    INSERT INTO store.profile_identity SELECT * FROM store.profile_document_identity(document, v);
    RETURN 'new';
  END IF;

  -- A version loaded before identity was kept gets its identity now.
  IF NOT EXISTS (SELECT FROM store.profile_identity i WHERE i.profile = p AND i.version = v) THEN
    INSERT INTO store.profile_identity SELECT * FROM store.profile_document_identity(document, v);
  END IF;

  WITH loading AS (
    SELECT * FROM store.profile_document_registers(document, v)
  ), loaded AS (
    SELECT * FROM store.profile_registers r WHERE r.profile = p AND r.version = v
  ), loading_stored AS (
    SELECT * FROM store.profile_document_stored(document, v)
  ), loaded_stored AS (
    SELECT * FROM store.profile_stored s WHERE s.profile = p AND s.version = v
  ), loading_identity AS (
    SELECT * FROM store.profile_document_identity(document, v)
  ), loaded_identity AS (
    SELECT * FROM store.profile_identity i WHERE i.profile = p AND i.version = v
  )
  SELECT string_agg(DISTINCT d.key, ', ') INTO differing
  FROM ((SELECT coalesce(register_key, '(no key)') AS key
         FROM ((SELECT * FROM loading EXCEPT ALL SELECT * FROM loaded)
               UNION ALL
               (SELECT * FROM loaded EXCEPT ALL SELECT * FROM loading)) r)
        UNION ALL
        (SELECT format('%s %s', store, coalesce(register_key, '(no key)'))
         FROM ((SELECT * FROM loading_stored EXCEPT ALL SELECT * FROM loaded_stored)
               UNION ALL
               (SELECT * FROM loaded_stored EXCEPT ALL SELECT * FROM loading_stored)) s)
        UNION ALL
        (SELECT format('identity %s', identity_check)
         FROM ((SELECT * FROM loading_identity EXCEPT ALL SELECT * FROM loaded_identity)
               UNION ALL
               (SELECT * FROM loaded_identity EXCEPT ALL SELECT * FROM loading_identity)) i)) d;
  IF differing IS NOT NULL THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('profile %s version %s is already loaded with other registers: %s',
                       p, v, differing),
      HINT = 'A loaded version never changes: give the profile a new version.';
  END IF;
  RETURN 'already loaded';
END
$$;

-- Each probe read as it came: the words, or the failure (reason, exception
-- code, detail). Keyed on where, when and under which profile's identity
-- check, as a collector sends it; a host and port are unique only per
-- collector. The read's table, address and count are its profile version's
-- (store.profile_identity).
-- contract: central/test/ingest.sql
CREATE TABLE store.probe_reads (
  endpoint_host text NOT NULL,
  endpoint_port integer NOT NULL,
  unit_id smallint NOT NULL,
  probed_at timestamptz NOT NULL,
  profile text NOT NULL,
  profile_version bigint NOT NULL,
  identity_check store.identity_check NOT NULL,
  words integer[],
  reason store.missed_reason,
  exception_code smallint,
  detail text,
  collector_id text NOT NULL REFERENCES store.collectors (id),
  batch_id uuid NOT NULL REFERENCES store.batches (batch_id),
  FOREIGN KEY (profile, profile_version, identity_check)
    REFERENCES store.profile_identity (profile, version, identity_check),
  CONSTRAINT probe_reads_outcome CHECK ((words IS NULL) <> (reason IS NULL)),
  CONSTRAINT probe_reads_key UNIQUE
    (collector_id, endpoint_host, endpoint_port, unit_id, probed_at, profile, identity_check)
);

COMMENT ON COLUMN store.probe_reads.probed_at IS 'The collector''s clock when the probe of the unit started; see the batch''s clock_source.';

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['profile_identity', 'probe_reads'] LOOP
    EXECUTE format(
      'CREATE TRIGGER refuse_change BEFORE UPDATE OR DELETE ON store.%I
         FOR EACH ROW EXECUTE FUNCTION store.refuse_change()', t);
    EXECUTE format(
      'CREATE TRIGGER refuse_truncate BEFORE TRUNCATE ON store.%I
         FOR EACH STATEMENT EXECUTE FUNCTION store.refuse_change()', t);
  END LOOP;
END
$$;

-- A checked batch's probe reads as rows; none when it carries none.
CREATE FUNCTION store.batch_probe_reads(b jsonb) RETURNS TABLE(endpoint_host text, endpoint_port integer, unit_id smallint, probed_at timestamp with time zone, profile text, profile_version bigint, identity_check store.identity_check, words integer[], reason store.missed_reason, exception_code smallint, detail text)
    LANGUAGE sql STABLE
    AS $$
  SELECT p -> 'endpoint' ->> 'host', (p -> 'endpoint' ->> 'port')::numeric::integer,
         (p ->> 'unit_id')::numeric::smallint, (p ->> 'probed_at')::timestamptz,
         p ->> 'profile', (p ->> 'profile_version')::numeric::bigint,
         (p ->> 'check')::store.identity_check,
         CASE WHEN jsonb_typeof(p -> 'words') = 'array'
              THEN ARRAY(SELECT w::numeric::integer FROM jsonb_array_elements_text(p -> 'words') w)
         END,
         (p ->> 'reason')::store.missed_reason, (p ->> 'exception_code')::numeric::smallint,
         p ->> 'detail'
  FROM jsonb_array_elements(coalesce(b -> 'probe_reads', '[]')) p
$$;

-- A probe read's fields: words, or a failure of the read itself.
-- contract: central/test/schema.sql
CREATE FUNCTION store.check_probe_read(v jsonb, path text) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM store.check_object(v, path, ARRAY[
    'endpoint', 'unit_id', 'probed_at', 'profile', 'profile_version', 'check', 'words', 'reason',
    'exception_code', 'detail']);
  PERFORM store.check_object(v -> 'endpoint', path || '.endpoint', ARRAY['host', 'port']);
  PERFORM store.check_string(v -> 'endpoint' -> 'host', path || '.endpoint.host', 2147483647);
  PERFORM store.check_integer(v -> 'endpoint' -> 'port', path || '.endpoint.port', 1, 65535);
  PERFORM store.check_integer(v -> 'unit_id', path || '.unit_id', 1, 247);
  PERFORM store.check_time(v -> 'probed_at', path || '.probed_at', 6, 'microseconds');
  PERFORM store.check_string(v -> 'profile', path || '.profile', 2147483647);
  PERFORM store.check_count(v -> 'profile_version', path || '.profile_version', 1);
  PERFORM store.check_enum(v -> 'check', path || '.check',
    enum_range(NULL::store.identity_check)::text[]);
  IF v -> 'words' = 'null'::jsonb THEN
    PERFORM store.check_enum(v -> 'reason', path || '.reason',
      ARRAY(SELECT r::text FROM unnest(enum_range(NULL::store.missed_reason)) r
            WHERE r NOT IN ('decode', 'profile_mismatch')));
    IF v -> 'exception_code' <> 'null'::jsonb THEN
      PERFORM store.check_integer(v -> 'exception_code', path || '.exception_code', 1, 255);
    END IF;
    IF v -> 'detail' <> 'null'::jsonb THEN
      PERFORM store.check_string(v -> 'detail', path || '.detail', 200);
    END IF;
  ELSE
    PERFORM store.check_words(v -> 'words', path || '.words', 1, 125);
    IF v -> 'reason' <> 'null'::jsonb THEN
      PERFORM store.reject(path || '.reason', 'must be null when there are words');
    END IF;
    IF v -> 'exception_code' <> 'null'::jsonb THEN
      PERFORM store.reject(path || '.exception_code', 'must be null when there are words');
    END IF;
    IF v -> 'detail' <> 'null'::jsonb THEN
      PERFORM store.reject(path || '.detail', 'must be null when there are words');
    END IF;
  END IF;
END
$$;

-- Batches with probe reads (optional) are checked as the other optional
-- sections are.
-- contract: central/test/schema.sql
CREATE OR REPLACE FUNCTION store.check_batch(b jsonb) RETURNS void
    LANGUAGE plpgsql
    AS $_$
DECLARE
  e record;
BEGIN
  PERFORM store.check_object(b, 'batch', ARRAY[
    'schema_version', 'batch_id', 'sent_at', 'clock', 'backlog', 'readings', 'missed_reads'],
    ARRAY['firmware_reads', 'clock_checks', 'latency', 'stored_entries', 'meter_clock_reads',
          'fill_results', 'probe_reads']);
  IF b -> 'schema_version' <> '1'::jsonb THEN
    PERFORM store.reject('batch.schema_version', 'must be 1');
  END IF;
  PERFORM store.check_match(b -> 'batch_id', 'batch.batch_id',
    '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$', 'a UUID');
  PERFORM store.check_datetime(b -> 'sent_at', 'batch.sent_at');

  PERFORM store.check_object(b -> 'clock', 'batch.clock', ARRAY['source', 'last_sync_at']);
  PERFORM store.check_enum(b -> 'clock' -> 'source', 'batch.clock.source',
    enum_range(NULL::store.clock_source)::text[]);
  PERFORM store.check_nullable_datetime(b -> 'clock' -> 'last_sync_at', 'batch.clock.last_sync_at');

  PERFORM store.check_object(b -> 'backlog', 'batch.backlog', ARRAY[
    'events', 'bytes', 'batches', 'oldest', 'max_bytes', 'refused', 'discarded_files',
    'quarantined'], ARRAY['config']);
  IF b -> 'backlog' ? 'config' THEN
    PERFORM store.check_config_report(b -> 'backlog' -> 'config', 'batch.backlog.config');
  END IF;
  PERFORM store.check_count(b -> 'backlog' -> f, 'batch.backlog.' || f, 0)
    FROM unnest(ARRAY['events', 'bytes', 'batches', 'refused', 'discarded_files', 'quarantined']) f;
  PERFORM store.check_count(b -> 'backlog' -> 'max_bytes', 'batch.backlog.max_bytes', 1);
  PERFORM store.check_nullable_datetime(b -> 'backlog' -> 'oldest', 'batch.backlog.oldest');

  PERFORM store.check_array(b -> 'readings', 'batch.readings', 0, 2147483647);
  FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'readings') WITH ORDINALITY LOOP
    PERFORM store.check_reading(e.value, format('batch.readings[%s]', e.i));
  END LOOP;

  PERFORM store.check_array(b -> 'missed_reads', 'batch.missed_reads', 0, 2147483647);
  FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'missed_reads') WITH ORDINALITY LOOP
    PERFORM store.check_missed_read(e.value, format('batch.missed_reads[%s]', e.i));
  END LOOP;

  IF b ? 'firmware_reads' THEN
    PERFORM store.check_array(b -> 'firmware_reads', 'batch.firmware_reads', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'firmware_reads') WITH ORDINALITY LOOP
      PERFORM store.check_firmware_read(e.value, format('batch.firmware_reads[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'clock_checks' THEN
    PERFORM store.check_array(b -> 'clock_checks', 'batch.clock_checks', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'clock_checks') WITH ORDINALITY LOOP
      PERFORM store.check_clock_check(e.value, format('batch.clock_checks[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'latency' THEN
    PERFORM store.check_array(b -> 'latency', 'batch.latency', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'latency') WITH ORDINALITY LOOP
      PERFORM store.check_latency_day(e.value, format('batch.latency[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'stored_entries' THEN
    PERFORM store.check_array(b -> 'stored_entries', 'batch.stored_entries', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'stored_entries') WITH ORDINALITY LOOP
      PERFORM store.check_stored_entry(e.value, format('batch.stored_entries[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'meter_clock_reads' THEN
    PERFORM store.check_array(b -> 'meter_clock_reads', 'batch.meter_clock_reads', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'meter_clock_reads') WITH ORDINALITY LOOP
      PERFORM store.check_meter_clock_read(e.value, format('batch.meter_clock_reads[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'fill_results' THEN
    PERFORM store.check_array(b -> 'fill_results', 'batch.fill_results', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'fill_results') WITH ORDINALITY LOOP
      PERFORM store.check_fill_result(e.value, format('batch.fill_results[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'probe_reads' THEN
    PERFORM store.check_array(b -> 'probe_reads', 'batch.probe_reads', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'probe_reads') WITH ORDINALITY LOOP
      PERFORM store.check_probe_read(e.value, format('batch.probe_reads[%s]', e.i));
    END LOOP;
  END IF;
END
$_$;

-- A checked batch's probe reads against the catalog. A read under a profile
-- version whose identity the store has not loaded is refused with 503, as a
-- reading is, so the collector sends it again once it is; one of a check its
-- version does not have, with 422.
-- contract: central/test/ingest.sql
CREATE FUNCTION store.check_probe_catalog(b jsonb) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
  e record;
BEGIN
  FOR e IN
    SELECT ordinality - 1 AS i, x ->> 'profile' AS profile,
           (x ->> 'profile_version')::numeric::bigint AS version
    FROM jsonb_array_elements(coalesce(b -> 'probe_reads', '[]')) WITH ORDINALITY r(x)
    WHERE NOT EXISTS (
      SELECT FROM store.profile_identity c
      WHERE (c.profile, c.version, c.identity_check::text)
            = (x ->> 'profile', (x ->> 'profile_version')::numeric::bigint, x ->> 'check'))
    ORDER BY i
  LOOP
    IF NOT EXISTS (SELECT FROM store.profile_identity c
                   WHERE (c.profile, c.version) = (e.profile, e.version)) THEN
      RAISE SQLSTATE 'PT503' USING
        MESSAGE = format('batch.probe_reads[%s]: profile %s version %s has no identity loaded in the store',
                         e.i, e.profile, e.version),
        HINT = 'Load it with central/bin/load-profiles; the batch is accepted once it is.';
    END IF;
    PERFORM store.reject(format('batch.probe_reads[%s].check', e.i),
      format('is not an identity check of profile %s version %s', e.profile, e.version));
  END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION api.ingest(jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
DECLARE
  b jsonb := $1;
  caller text := store.caller();
  id uuid;
  owner text;
  first_received timestamptz;
  resent boolean;
  readings_in integer;
  readings_new integer;
  readings_conflicting integer;
  missed_in integer;
  missed_new integer;
  firmware_in integer;
  firmware_new integer;
  firmware_conflicting integer;
  checks_in integer;
  checks_new integer;
  checks_conflicting integer;
  latency_in integer;
  latency_new integer;
  latency_conflicting integer;
  entries_in integer;
  entries_new integer;
  entries_conflicting integer;
  meter_clocks_in integer;
  meter_clocks_new integer;
  meter_clocks_conflicting integer;
  probes_in integer;
  probes_new integer;
  probes_conflicting integer;
  unknown_requests uuid[];
  fills jsonb;
BEGIN
  IF caller IS NULL THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE = 'the caller is not a registered collector';
  END IF;
  PERFORM store.check_batch(b);
  PERFORM store.check_catalog(b);
  PERFORM store.check_copied_catalog(b);
  PERFORM store.check_latency(b);
  PERFORM store.check_probe_catalog(b);
  id := (b ->> 'batch_id')::uuid;
  readings_in := jsonb_array_length(b -> 'readings');
  missed_in := jsonb_array_length(b -> 'missed_reads');
  firmware_in := coalesce(jsonb_array_length(b -> 'firmware_reads'), 0);
  checks_in := coalesce(jsonb_array_length(b -> 'clock_checks'), 0);
  latency_in := coalesce(jsonb_array_length(b -> 'latency'), 0);
  entries_in := coalesce(jsonb_array_length(b -> 'stored_entries'), 0);
  meter_clocks_in := coalesce(jsonb_array_length(b -> 'meter_clock_reads'), 0);
  probes_in := coalesce(jsonb_array_length(b -> 'probe_reads'), 0);

  INSERT INTO store.batches
    (batch_id, collector_id, received_at, clock_source, clock_last_sync_at, readings, missed_reads)
  VALUES
    (id, caller, now(), (b -> 'clock' ->> 'source')::store.clock_source,
     (b -> 'clock' ->> 'last_sync_at')::timestamptz, readings_in, missed_in)
  ON CONFLICT (batch_id) DO NOTHING;
  resent := NOT FOUND;

  SELECT collector_id, received_at INTO owner, first_received
    FROM store.batches WHERE batch_id = id;
  IF owner <> caller THEN
    RAISE SQLSTATE 'PT409' USING MESSAGE = format('batch %s was sent by another collector', id);
  END IF;

  WITH inserted AS (
    INSERT INTO store.readings
      (meter_serial, register_key, read_at, value, profile, profile_version, endpoint_host,
       endpoint_port, unit_id, product_code, collector_id, batch_id)
    SELECT r.*, caller, id FROM store.batch_readings(b) r
    ON CONFLICT (meter_serial, register_key, read_at) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO readings_new FROM inserted;

  WITH differing AS (
    SELECT r.*
    FROM store.batch_readings(b) r
    JOIN store.readings s USING (meter_serial, register_key, read_at)
    WHERE (s.value::text, s.profile, s.profile_version, s.endpoint_host, s.endpoint_port,
           s.unit_id, s.product_code)
          IS DISTINCT FROM
          (r.value::text, r.profile, r.profile_version, r.endpoint_host, r.endpoint_port,
           r.unit_id, r.product_code)
  ), kept AS (
    INSERT INTO store.reading_conflicts
      (meter_serial, register_key, read_at, value, profile, profile_version, endpoint_host,
       endpoint_port, unit_id, product_code, collector_id, batch_id, received_at)
    SELECT d.*, caller, id, now() FROM differing d
    ON CONFLICT DO NOTHING
  )
  SELECT count(*) INTO readings_conflicting FROM differing;

  WITH inserted AS (
    INSERT INTO store.missed_reads
      (meter_serial, register_key, read_at, reason, exception_code, detail, attempts, raw_words,
       profile, profile_version, endpoint_host, endpoint_port, unit_id, collector_id, batch_id)
    SELECT m.*, caller, id FROM store.batch_missed_reads(b) m
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, register_key, read_at)
      DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO missed_new FROM inserted;

  WITH inserted AS (
    INSERT INTO store.firmware_reads
      (meter_serial, product_code, read_at, software, firmware_1, firmware_2, modbus_version,
       endpoint_host, endpoint_port, unit_id, collector_id, batch_id)
    SELECT f.*, caller, id FROM store.batch_firmware_reads(b) f
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, read_at) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO firmware_new FROM inserted;

  -- Counted, not kept: names are not charged on, and the stored record stands.
  SELECT count(*) INTO firmware_conflicting
  FROM store.batch_firmware_reads(b) f
  JOIN store.firmware_reads s USING (endpoint_host, endpoint_port, unit_id, read_at)
  WHERE s.collector_id = caller
    AND (s.meter_serial, s.product_code, s.software, s.firmware_1, s.firmware_2, s.modbus_version)
        IS DISTINCT FROM
        (f.meter_serial, f.product_code, f.software, f.firmware_1, f.firmware_2, f.modbus_version);

  WITH inserted AS (
    INSERT INTO store.clock_checks
      (t1, t4, trigger, server, outcome, t2_unix, t3_unix, address, stratum, leap, reference_id,
       collector_id, batch_id)
    SELECT c.*, caller, id FROM store.batch_clock_checks(b) c
    ON CONFLICT (collector_id, t1) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO checks_new FROM inserted;

  -- Counted, not kept, as firmware reads: the stored check stands.
  SELECT count(*) INTO checks_conflicting
  FROM store.batch_clock_checks(b) c
  JOIN store.clock_checks s ON s.collector_id = caller AND s.t1 = c.t1
  WHERE (s.t4, s.trigger, s.server, s.outcome, s.t2_unix, s.t3_unix, s.address, s.stratum,
         s.leap, s.reference_id)
        IS DISTINCT FROM
        (c.t4, c.trigger, c.server, c.outcome, c.t2_unix, c.t3_unix, c.address, c.stratum,
         c.leap, c.reference_id);

  WITH inserted AS (
    INSERT INTO store.latency_days
      (endpoint_host, endpoint_port, unit_id, day, poller_started_at, buckets_version, retries,
       timeouts, max_ms, buckets, late_data, late_exceptions, collector_id, batch_id)
    SELECT l.*, caller, id FROM store.batch_latency_days(b) l
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, day, poller_started_at)
      DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO latency_new FROM inserted;

  -- Counted, not kept, as clock checks: the stored entry stands.
  SELECT count(*) INTO latency_conflicting
  FROM store.batch_latency_days(b) l
  JOIN store.latency_days s
    ON (s.collector_id, s.endpoint_host, s.endpoint_port, s.unit_id, s.day, s.poller_started_at)
       = (caller, l.endpoint_host, l.endpoint_port, l.unit_id, l.day, l.poller_started_at)
  WHERE (s.buckets_version, s.retries, s.timeouts, s.max_ms, s.buckets, s.late_data,
         s.late_exceptions)
        IS DISTINCT FROM
        (l.buckets_version, l.retries, l.timeouts, l.max_ms, l.buckets, l.late_data,
         l.late_exceptions);

  WITH inserted AS (
    INSERT INTO store.stored_entries
      (meter_serial, store, register_key, meter_time, value, interval_s, profile, profile_version,
       product_code, slot, copied_at, request_id, endpoint_host, endpoint_port, unit_id,
       collector_id, batch_id)
    SELECT e.*, caller, id FROM store.batch_stored_entries(b) e
    ON CONFLICT (meter_serial, store, register_key, meter_time) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO entries_new FROM inserted;

  WITH differing AS (
    SELECT e.*
    FROM store.batch_stored_entries(b) e
    JOIN store.stored_entries s USING (meter_serial, store, register_key, meter_time)
    WHERE (s.value::text, s.interval_s, s.profile, s.profile_version, s.product_code)
          IS DISTINCT FROM
          (e.value::text, e.interval_s, e.profile, e.profile_version, e.product_code)
  ), kept AS (
    INSERT INTO store.stored_entry_conflicts
      (meter_serial, store, register_key, meter_time, value, interval_s, profile, profile_version,
       product_code, slot, copied_at, request_id, endpoint_host, endpoint_port, unit_id,
       collector_id, batch_id, received_at)
    SELECT d.*, caller, id, now() FROM differing d
    ON CONFLICT DO NOTHING
  )
  SELECT count(*) INTO entries_conflicting FROM differing;

  WITH inserted AS (
    INSERT INTO store.meter_clock_reads
      (endpoint_host, endpoint_port, unit_id, collector_at, meter_serial, profile,
       profile_version, meter_time, collector_id, batch_id)
    SELECT m.*, caller, id FROM store.batch_meter_clock_reads(b) m
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, collector_at) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO meter_clocks_new FROM inserted;

  WITH differing AS (
    SELECT m.*
    FROM store.batch_meter_clock_reads(b) m
    JOIN store.meter_clock_reads s
      ON (s.collector_id, s.endpoint_host, s.endpoint_port, s.unit_id, s.collector_at)
         = (caller, m.endpoint_host, m.endpoint_port, m.unit_id, m.collector_at)
    WHERE (s.meter_serial, s.profile, s.profile_version, s.meter_time)
          IS DISTINCT FROM (m.meter_serial, m.profile, m.profile_version, m.meter_time)
  ), kept AS (
    INSERT INTO store.meter_clock_read_conflicts
      (endpoint_host, endpoint_port, unit_id, collector_at, meter_serial, profile,
       profile_version, meter_time, collector_id, batch_id, received_at)
    SELECT d.*, caller, id, now() FROM differing d
    ON CONFLICT DO NOTHING
  )
  SELECT count(*) INTO meter_clocks_conflicting FROM differing;

  WITH inserted AS (
    INSERT INTO store.probe_reads
      (endpoint_host, endpoint_port, unit_id, probed_at, profile, profile_version,
       identity_check, words, reason, exception_code, detail, collector_id, batch_id)
    SELECT p.*, caller, id FROM store.batch_probe_reads(b) p
    ON CONFLICT ON CONSTRAINT probe_reads_key DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO probes_new FROM inserted;

  -- Counted, not kept, as firmware reads: no charge is computed from a probe.
  SELECT count(*) INTO probes_conflicting
  FROM store.batch_probe_reads(b) p
  JOIN store.probe_reads s
    USING (endpoint_host, endpoint_port, unit_id, probed_at, profile, identity_check)
  WHERE s.collector_id = caller
    AND (s.profile_version, s.words, s.reason, s.exception_code, s.detail)
        IS DISTINCT FROM (p.profile_version, p.words, p.reason, p.exception_code, p.detail);

  unknown_requests := jobs.link_batch(b, caller, id);
  fills := jobs.link_fills(b, caller, id);

  INSERT INTO store.uploads
    (batch_id, collector_id, received_at, sent_at, backlog_events, backlog_bytes,
     backlog_batches, backlog_oldest, backlog_max_bytes, backlog_refused,
     backlog_discarded_files, backlog_quarantined, readings_inserted, readings_duplicate,
     readings_conflicting, missed_reads_inserted, missed_reads_duplicate, config_digest,
     config_refused_digest, config_refusal_reason, stored_entries_inserted,
     stored_entries_duplicate, stored_entries_conflicting, meter_clock_reads_inserted,
     meter_clock_reads_duplicate, meter_clock_reads_conflicting)
  SELECT id, caller, now(), (b ->> 'sent_at')::timestamptz,
         (k ->> 'events')::numeric, (k ->> 'bytes')::numeric, (k ->> 'batches')::numeric,
         (k ->> 'oldest')::timestamptz, (k ->> 'max_bytes')::numeric,
         (k ->> 'refused')::numeric, (k ->> 'discarded_files')::numeric,
         (k ->> 'quarantined')::numeric,
         readings_new, readings_in - readings_new - readings_conflicting, readings_conflicting,
         missed_new, missed_in - missed_new,
         k -> 'config' ->> 'digest', k -> 'config' ->> 'refused_digest',
         k -> 'config' ->> 'reason',
         entries_new, entries_in - entries_new - entries_conflicting, entries_conflicting,
         meter_clocks_new, meter_clocks_in - meter_clocks_new - meter_clocks_conflicting,
         meter_clocks_conflicting
  FROM (SELECT b -> 'backlog' AS k) backlog;

  -- jobs and unknown_requests are left out when there are none.
  RETURN jsonb_build_object(
    'batch_id', id,
    'resent', resent,
    'first_received_at', first_received,
    'config_digest', registry.config_digest(registry.collector_config(caller)),
    'readings', jsonb_build_object(
      'received', readings_in,
      'inserted', readings_new,
      'duplicate', readings_in - readings_new - readings_conflicting,
      'conflicting', readings_conflicting),
    'missed_reads', jsonb_build_object(
      'received', missed_in,
      'inserted', missed_new,
      'duplicate', missed_in - missed_new),
    'firmware_reads', jsonb_build_object(
      'received', firmware_in,
      'inserted', firmware_new,
      'duplicate', firmware_in - firmware_new - firmware_conflicting,
      'conflicting', firmware_conflicting),
    'clock_checks', jsonb_build_object(
      'received', checks_in,
      'inserted', checks_new,
      'duplicate', checks_in - checks_new - checks_conflicting,
      'conflicting', checks_conflicting),
    'latency', jsonb_build_object(
      'received', latency_in,
      'inserted', latency_new,
      'duplicate', latency_in - latency_new - latency_conflicting,
      'conflicting', latency_conflicting),
    'stored_entries', jsonb_build_object(
      'received', entries_in,
      'inserted', entries_new,
      'duplicate', entries_in - entries_new - entries_conflicting,
      'conflicting', entries_conflicting),
    'meter_clock_reads', jsonb_build_object(
      'received', meter_clocks_in,
      'inserted', meter_clocks_new,
      'duplicate', meter_clocks_in - meter_clocks_new - meter_clocks_conflicting,
      'conflicting', meter_clocks_conflicting),
    'probe_reads', jsonb_build_object(
      'received', probes_in,
      'inserted', probes_new,
      'duplicate', probes_in - probes_new - probes_conflicting,
      'conflicting', probes_conflicting),
    'fill_results', fills)
    || jsonb_strip_nulls(jsonb_build_object(
         'jobs', jobs.pending(caller),
         'unknown_requests', to_jsonb(unknown_requests)));
END
$_$;

-- Per registered target, as registered now; probed: in service, with no
-- profile, on an endpoint in service that we poll, so probed rather than
-- read, and never expected to give readings.
-- contract: central/test/health.sql
CREATE OR REPLACE VIEW health.targets AS
  WITH t AS (SELECT collector_silent_after, meter_silent_intervals, backlog_near_capacity, lookback, set_at, endpoint_error_rate, snapshot_missed_margin, history_behind_after, snapshot_behind_after_elite_500, load_survey_behind_after_elite_440, load_survey_behind_after_elite_500 FROM health.thresholds),
  g AS (
    SELECT g.endpoint_id, g.unit_id, g.in_service, g.profile, e.collector_id, e.host, e.port,
           e.polled_by_other_system,
           g.in_service AND e.in_service AND NOT e.polled_by_other_system
             AND g.profile IS NOT NULL AS expected,
           g.in_service AND e.in_service AND NOT e.polled_by_other_system
             AND g.profile IS NULL AS probed,
           coalesce(g.interval_ms, e.interval_ms) * interval '1 millisecond' AS expected_interval,
           coalesce(
             (SELECT max(upper(x.period)) FROM registry.target_history x
              WHERE (x.endpoint_id, x.unit_id) = (g.endpoint_id, g.unit_id) AND NOT x.in_service
                AND upper(x.period) <= now()),
             (SELECT min(x.valid_from) FROM registry.target_versions x
              WHERE (x.endpoint_id, x.unit_id) = (g.endpoint_id, g.unit_id)))
             AS in_service_since,
           (SELECT m.serial FROM registry.meter_history m
            WHERE (m.endpoint_id, m.unit_id) = (g.endpoint_id, g.unit_id) AND m.in_service
              AND m.period @> now()) AS serial
    FROM registry.target_history g
    JOIN registry.endpoint_history e ON e.endpoint_id = g.endpoint_id AND e.period @> now()
    WHERE g.period @> now()
  )
  SELECT g.endpoint_id, g.unit_id, g.in_service, g.collector_id, g.host, g.port, g.profile,
         g.serial, g.polled_by_other_system, g.expected, g.expected_interval, g.in_service_since,
         l.reading_at AS last_reading_at, l.missed_at AS last_missed_read_at,
         g.expected
           AND greatest(l.reading_at, g.in_service_since)
               < now() - t.meter_silent_intervals * g.expected_interval AS silent,
         g.probed
  FROM g
  CROSS JOIN t
  LEFT JOIN LATERAL (
    -- Over every in-service period of the target's endpoint, at its address then.
    SELECT max(r.read_at) AS reading_at, max(x.read_at) AS missed_at
    FROM registry.endpoint_history a
    CROSS JOIN LATERAL (
      SELECT max(r.read_at) AS read_at FROM store.readings r
      WHERE (r.collector_id, r.endpoint_host, r.endpoint_port, r.unit_id)
            = (a.collector_id, a.host, a.port, g.unit_id)
        AND r.read_at >= lower(a.period) AND (upper(a.period) IS NULL OR r.read_at < upper(a.period))
    ) r
    CROSS JOIN LATERAL (
      SELECT max(x.read_at) AS read_at FROM store.missed_reads x
      WHERE (x.collector_id, x.endpoint_host, x.endpoint_port, x.unit_id)
            = (a.collector_id, a.host, a.port, g.unit_id)
        AND x.read_at >= lower(a.period) AND (upper(a.period) IS NULL OR x.read_at < upper(a.period))
    ) x
    WHERE a.endpoint_id = g.endpoint_id AND a.in_service
  ) l ON true;

GRANT SELECT ON TABLE health.targets TO monitor;

-- Per probed target, its latest probe at its endpoint's address now, per
-- profile the probe tried: the product code and serial as text, whether
-- that profile accepts the code, whether the unit answered (words, or an
-- exception other than the gateway's 0A and 0B), and each read as it came.
-- Text is read as the collector reads it (Alavi.Profile.Text): the words'
-- bytes without trailing NULs, then without surrounding ASCII whitespace,
-- if what is left is non-empty printable ASCII; else NULL.
-- contract: central/test/health.sql
CREATE VIEW health.target_identities AS
  WITH g AS (
    SELECT g.endpoint_id, g.unit_id, g.collector_id, g.host, g.port,
           (SELECT max(p.probed_at) FROM store.probe_reads p
            WHERE (p.collector_id, p.endpoint_host, p.endpoint_port, p.unit_id)
                  = (g.collector_id, g.host, g.port, g.unit_id)) AS probed_at
    FROM health.targets g
    WHERE g.probed
  ), r AS (
    SELECT g.endpoint_id, g.unit_id, g.collector_id, g.host, g.port, g.probed_at, p.profile,
           p.profile_version,
           max(x.text) FILTER (WHERE p.identity_check = 'product_code') AS product_code,
           max(x.text) FILTER (WHERE p.identity_check = 'serial') AS serial,
           bool_or(p.words IS NOT NULL
                   OR (p.reason = 'exception' AND p.exception_code NOT IN (10, 11))) AS answered,
           jsonb_object_agg(p.identity_check::text,
             CASE WHEN p.words IS NOT NULL THEN to_jsonb(p.words)
                  ELSE jsonb_strip_nulls(jsonb_build_object(
                         'reason', p.reason, 'exception_code', p.exception_code,
                         'detail', p.detail)) END) AS reads
    FROM g
    JOIN store.probe_reads p
      ON (p.collector_id, p.endpoint_host, p.endpoint_port, p.unit_id, p.probed_at)
         = (g.collector_id, g.host, g.port, g.unit_id, g.probed_at)
    CROSS JOIN LATERAL (
      SELECT CASE WHEN encode(t, 'hex') ~ '^(2[0-9a-f]|[3-6][0-9a-f]|7[0-9a-e])+$'
                  THEN convert_from(t, 'UTF8') END
      FROM (SELECT btrim(rtrim(decode(string_agg(lpad(to_hex(w), 4, '0'), '' ORDER BY n), 'hex'),
                               '\x00'::bytea),
                         '\x090a0b0c0d20'::bytea) AS t
            FROM unnest(p.words) WITH ORDINALITY u(w, n)) b
    ) x(text)
    GROUP BY g.endpoint_id, g.unit_id, g.collector_id, g.host, g.port, g.probed_at, p.profile,
             p.profile_version
  )
  SELECT r.endpoint_id, r.unit_id, r.collector_id, r.host, r.port, r.probed_at, r.profile,
         r.profile_version, r.product_code, r.serial,
         coalesce(r.product_code = ANY (c.accept), false) AS accepted, r.answered, r.reads
  FROM r
  JOIN store.profile_identity c
    ON (c.profile, c.version, c.identity_check) = (r.profile, r.profile_version, 'product_code');

GRANT SELECT ON TABLE health.target_identities TO monitor;

-- Per probed target, the verdict of its latest probe: identified (a profile
-- accepts the product code read), unsupported (a product code read, none
-- accepted), unidentified (an answer, no product code), unanswered, or NULL
-- before its first probe; and a detail for people, its text cut to 100
-- characters with control characters as ?.
-- contract: central/test/health.sql
CREATE VIEW health.probed_targets AS
  SELECT g.endpoint_id, g.unit_id, g.collector_id, g.host, g.port, g.in_service_since,
         max(i.probed_at) AS probed_at,
         CASE WHEN max(i.probed_at) IS NULL THEN NULL
              WHEN bool_or(i.accepted) THEN 'identified'
              WHEN bool_or(i.product_code IS NOT NULL) THEN 'unsupported'
              WHEN bool_or(i.answered) THEN 'unidentified'
              ELSE 'unanswered' END AS verdict,
         CASE WHEN max(i.probed_at) IS NULL THEN 'no probe since it came into service'
              ELSE format('probed at %s: %s', max(i.probed_at),
                          string_agg(format('%s %s', i.profile,
                                            CASE WHEN i.product_code IS NOT NULL
                                                 THEN format('product code %s%s, serial %s',
                                                             i.product_code,
                                                             CASE WHEN i.accepted THEN ' (accepted)'
                                                                  ELSE ' (not accepted)' END,
                                                             coalesce(i.serial, 'none'))
                                                 ELSE regexp_replace(left(i.reads::text, 100),
                                                                     '[[:cntrl:]]', '?', 'g') END),
                                     '; ' ORDER BY i.profile)) END AS detail
  FROM health.targets g
  LEFT JOIN health.target_identities i USING (endpoint_id, unit_id)
  WHERE g.probed
  GROUP BY g.endpoint_id, g.unit_id, g.collector_id, g.host, g.port, g.in_service_since;

GRANT SELECT ON TABLE health.probed_targets TO monitor;

-- One row per problem. A probed target raises target_identified,
-- target_unsupported or target_unidentified from its latest probe, and
-- target_never_read when nothing answered it or no probe has come a day
-- after it came into service; never while its endpoint or collector is
-- silent. The kinds: central/README.md.
-- contract: central/test/health.sql, central/test/collector_config.sql,
--   central/test/endpoints.sql
CREATE OR REPLACE VIEW health.problems AS
  WITH collectors AS MATERIALIZED (SELECT * FROM health.collectors),
  targets AS MATERIALIZED (
    SELECT g.*, coalesce(g.last_reading_at >= g.in_service_since, false) AS was_read
    FROM health.targets g
  ),
  silent_endpoints AS MATERIALIZED (
    SELECT g.endpoint_id, g.collector_id, g.host, g.port, count(*) AS units,
           max(g.last_reading_at) FILTER (WHERE g.was_read) AS last_reading_at,
           max(g.last_missed_read_at) AS last_missed_read_at,
           min(g.expected_interval) AS expected_interval
    FROM targets g
    JOIN collectors c USING (collector_id)
    WHERE g.expected AND NOT c.silent
    GROUP BY g.endpoint_id, g.collector_id, g.host, g.port
    HAVING bool_and(g.silent)
  ),
  erroring_endpoints AS MATERIALIZED (
    SELECT e.* FROM health.endpoints e
    WHERE e.erroring
      AND NOT EXISTS (SELECT FROM silent_endpoints s WHERE s.endpoint_id = e.endpoint_id)
  ),
  closing AS MATERIALIZED (
    SELECT p.endpoint_id, p.collector_id, p.host, p.port, m.read_at AS closed_at,
           r.read_at AS last_reading_at, t.lookback
    FROM (SELECT endpoint_id, collector_id, host, port FROM silent_endpoints
          UNION ALL
          SELECT endpoint_id, collector_id, host, port FROM erroring_endpoints) p
    CROSS JOIN health.thresholds t
    CROSS JOIN LATERAL (
      SELECT x.read_at, x.reason, x.detail FROM store.missed_reads x
      WHERE (x.collector_id, x.endpoint_host, x.endpoint_port) = (p.collector_id, p.host, p.port)
        AND x.read_at >= now() - t.lookback
      ORDER BY x.read_at DESC
      LIMIT 1
    ) m
    CROSS JOIN LATERAL (
      SELECT max(x.read_at) AS read_at FROM store.readings x
      WHERE (x.collector_id, x.endpoint_host, x.endpoint_port) = (p.collector_id, p.host, p.port)
        AND x.read_at >= now() - t.lookback
    ) r
    WHERE m.reason = 'unreachable' AND m.detail = 'closed'
      AND (r.read_at IS NULL OR r.read_at < m.read_at)
  )
  SELECT 'collector_silent' AS kind, c.collector_id AS subject,
         c.collector_id, NULL::text AS endpoint_id, NULL::text AS host, NULL::integer AS port,
         NULL::smallint AS unit_id, NULL::text AS serial,
         format('no upload since %s (%s endpoints in service)',
                coalesce(c.last_upload_at::text, 'it was registered'), c.endpoints) AS detail
  FROM collectors c WHERE c.silent
  UNION ALL
  SELECT 'backlog_near_capacity', c.collector_id, c.collector_id, NULL, NULL, NULL, NULL, NULL,
         format('backlog %s of %s bytes (%s%%), oldest %s', c.backlog_bytes, c.backlog_max_bytes,
                round(c.backlog_used * 100, 1), c.backlog_oldest)
  FROM collectors c WHERE c.backlog_near_capacity
  UNION ALL
  SELECT 'backlog_refused', c.collector_id, c.collector_id, NULL, NULL, NULL, NULL, NULL,
         format('%s events refused since the collector started', c.backlog_refused)
  FROM collectors c WHERE c.has_refused
  UNION ALL
  SELECT 'backlog_discarded', c.collector_id, c.collector_id, NULL, NULL, NULL, NULL, NULL,
         format('%s .discarded files in the buffer', c.backlog_discarded_files)
  FROM collectors c WHERE c.has_discarded
  UNION ALL
  SELECT 'backlog_quarantined', c.collector_id, c.collector_id, NULL, NULL, NULL, NULL, NULL,
         format('%s batches in quarantine', c.backlog_quarantined)
  FROM collectors c WHERE c.has_quarantined
  UNION ALL
  SELECT 'config_refused', c.collector_id, c.collector_id, NULL, NULL, NULL, NULL, NULL,
         format('refused the served config %s (%s); still applying %s', c.config_refused_digest,
                regexp_replace(c.config_refusal_reason, '[[:cntrl:]]', '?', 'g'), c.config_digest)
  FROM collectors c WHERE c.has_config_refused
  UNION ALL
  SELECT 'clock_unchecked', k.collector_id, k.collector_id, NULL, NULL, NULL, NULL, NULL,
         CASE WHEN k.last_check_at IS NULL THEN 'no clock check since it was registered'
         ELSE format('no answered clock check since %s; the last check, at %s by its clock, '
                     || 'was %s from %s',
                     coalesce(k.last_answered_at::text, 'it was registered'), k.last_check_at,
                     k.last_outcome || CASE WHEN k.last_outcome = 'kiss_of_death'
                                            THEN ' ' || k.last_reference ELSE '' END,
                     k.last_server)
         END
  FROM health.collector_clocks k WHERE k.unchecked
  UNION ALL
  SELECT CASE WHEN e.last_reading_at IS NULL THEN 'endpoint_never_read' ELSE 'endpoint_silent' END,
         e.endpoint_id, e.collector_id, e.endpoint_id, e.host, e.port, NULL, NULL,
         format('no reading from %s since %s (expected every %s; %s), at %s:%s via %s',
                CASE WHEN e.units = 1 THEN 'its one unit' ELSE format('any of its %s units', e.units)
                END,
                coalesce(e.last_reading_at::text,
                         CASE WHEN e.units = 1 THEN 'it came into service'
                              ELSE 'they came into service' END),
                e.expected_interval,
                coalesce('last missed read ' || e.last_missed_read_at, 'no missed read'),
                e.host, e.port, e.collector_id)
  FROM silent_endpoints e
  WHERE NOT EXISTS (SELECT FROM closing k WHERE k.endpoint_id = e.endpoint_id)
  UNION ALL
  SELECT 'endpoint_closes_connections', e.endpoint_id, e.collector_id, e.endpoint_id, e.host,
         e.port, NULL, NULL,
         format('took the last connection and closed it before sending a byte, at %s; '
                || 'no reading %s; at %s:%s via %s',
                e.closed_at, coalesce('since ' || e.last_reading_at, 'within ' || e.lookback),
                e.host, e.port, e.collector_id)
  FROM closing e
  UNION ALL
  SELECT CASE WHEN g.was_read THEN 'target_silent' ELSE 'target_never_read' END,
         format('%s unit %s', g.endpoint_id, g.unit_id),
         g.collector_id, g.endpoint_id, g.host, g.port, g.unit_id, g.serial,
         format('no reading since %s (expected every %s; %s), at %s:%s unit %s '
                || 'via %s, profile %s, %s',
                CASE WHEN g.was_read THEN g.last_reading_at::text ELSE 'it came into service' END,
                g.expected_interval,
                coalesce('last missed read ' || g.last_missed_read_at, 'no missed read'),
                g.host, g.port, g.unit_id, g.collector_id, g.profile,
                coalesce('meter ' || g.serial, 'no meter placed'))
  FROM targets g
  JOIN collectors c USING (collector_id)
  WHERE g.silent AND NOT c.silent
    AND NOT EXISTS (SELECT FROM silent_endpoints e WHERE e.endpoint_id = g.endpoint_id)
  UNION ALL
  SELECT CASE p.verdict WHEN 'identified' THEN 'target_identified'
                        WHEN 'unsupported' THEN 'target_unsupported'
                        WHEN 'unidentified' THEN 'target_unidentified'
                        ELSE 'target_never_read' END,
         format('%s unit %s', p.endpoint_id, p.unit_id),
         p.collector_id, p.endpoint_id, p.host, p.port, p.unit_id, NULL,
         format('%s; at %s:%s unit %s via %s, no profile', p.detail, p.host, p.port, p.unit_id,
                p.collector_id) COLLATE "default"
  FROM health.probed_targets p
  JOIN collectors c USING (collector_id)
  WHERE NOT c.silent
    AND NOT EXISTS (SELECT FROM silent_endpoints e WHERE e.endpoint_id = p.endpoint_id)
    AND (p.verdict IS NOT NULL OR p.in_service_since < now() - interval '1 day')
  UNION ALL
  SELECT CASE WHEN m.last_reading_at >= m.in_service_since THEN 'meter_silent'
              ELSE 'meter_never_read' END,
         m.serial, m.collector_id, m.endpoint_id, g.host, g.port, m.unit_id, m.serial,
         format('no reading since %s (expected every %s), on %s unit %s, collector %s',
                CASE WHEN m.last_reading_at >= m.in_service_since THEN m.last_reading_at::text
                     ELSE 'it came into service' END,
                m.expected_interval, m.endpoint_id, m.unit_id, m.collector_id)
  FROM health.meters m
  JOIN collectors c USING (collector_id)
  JOIN targets g USING (endpoint_id, unit_id)
  WHERE m.silent AND NOT c.silent AND NOT g.silent
  UNION ALL
  SELECT 'endpoint_errors', e.endpoint_id, e.collector_id, e.endpoint_id, e.host, e.port, NULL,
         NULL,
         format('%s of %s reads failed (%s%%) within %s, missed by reason %s, at %s:%s via %s',
                e.failed_reads, e.readings + e.missed_reads, round(e.error_rate * 100, 2),
                t.lookback, e.missed_by_reason, e.host, e.port, e.collector_id)
  FROM erroring_endpoints e
  CROSS JOIN health.thresholds t
  WHERE NOT EXISTS (SELECT FROM closing k WHERE k.endpoint_id = e.endpoint_id)
  UNION ALL
  SELECT 'unregistered_serial', u.serial, NULL, NULL, NULL, NULL, NULL, u.serial,
         format('%s readings, the last at %s, from %s', u.readings, u.last_reading_at,
                array_to_string(u.collectors, ', '))
  FROM health.unregistered_serials u
  UNION ALL
  SELECT 'misplaced_serial', p.serial, NULL, NULL, NULL, NULL, NULL, p.serial,
         string_agg(format('%s readings, the last at %s, at %s:%s unit %s via %s (registered at %s)',
                           p.readings, p.last_reading_at, p.endpoint_host, p.endpoint_port,
                           p.unit_id, p.collector_id, array_to_string(p.registered_at, ', ')),
                    '; ' ORDER BY p.collector_id, p.endpoint_host, p.endpoint_port, p.unit_id)
  FROM health.misplaced_serials p
  GROUP BY p.serial
  UNION ALL
  SELECT 'serial_at_several_places', u.serial, NULL, NULL, NULL, NULL, NULL, u.serial,
         string_agg(format('%s readings, the last at %s, at %s:%s unit %s via %s',
                           u.readings, u.last_reading_at, u.endpoint_host, u.endpoint_port,
                           u.unit_id, u.collector_id),
                    '; ' ORDER BY u.collector_id, u.endpoint_host, u.endpoint_port, u.unit_id)
  FROM health.unregistered_serial_places u
  GROUP BY u.serial
  HAVING count(*) > 1
  UNION ALL
  SELECT 'several_serials_at_place',
         format('%s:%s unit %s via %s', s.endpoint_host, s.endpoint_port, s.unit_id, s.collector_id),
         s.collector_id, NULL, s.endpoint_host, s.endpoint_port, s.unit_id, NULL,
         string_agg(format('%s: %s readings, %s missed reads, from %s to %s', s.serial,
                           s.readings, s.missed_reads, s.first_seen_at, s.last_seen_at),
                    '; ' ORDER BY s.first_seen_at, s.serial)
  FROM health.place_serials s
  GROUP BY s.collector_id, s.endpoint_host, s.endpoint_port, s.unit_id
  UNION ALL
  SELECT 'firmware_changed', f.serial, f.collector_id, NULL, f.endpoint_host, f.endpoint_port,
         f.unit_id, f.serial,
         format('software %s, firmware %s / %s, modbus %s (read %s) became '
                || 'software %s, firmware %s / %s, modbus %s (read %s), at %s:%s unit %s via %s',
                coalesce(f.previous_software, '(none)'), coalesce(f.previous_firmware_1, '(none)'),
                coalesce(f.previous_firmware_2, '(none)'),
                coalesce(f.previous_modbus_version, '(none)'), f.previous_read_at,
                coalesce(f.software, '(none)'), coalesce(f.firmware_1, '(none)'),
                coalesce(f.firmware_2, '(none)'), coalesce(f.modbus_version, '(none)'), f.first_read_at,
                f.endpoint_host, f.endpoint_port, f.unit_id, f.collector_id)
  FROM health.meter_firmware f
  CROSS JOIN health.thresholds t
  WHERE f.changed AND f.first_received_at > now() - t.lookback
  UNION ALL
  SELECT 'energy_backwards', e.serial, NULL, NULL, NULL, NULL, NULL, e.serial,
         string_agg(format('%s %s %s at %s (%s) after %s %s at %s (%s)%s',
                           e.register_key, e.value, e.unit, e.read_at,
                           e.collector_id || ', clock ' || e.clock_source
                           || CASE WHEN e.grounded THEN ', checked' ELSE ', unchecked' END,
                           e.previous_value, e.previous_unit, e.previous_read_at,
                           e.previous_collector_id || ', clock ' || e.previous_clock_source
                           || CASE WHEN e.previous_grounded THEN ', checked' ELSE ', unchecked' END,
                           CASE WHEN e.suspect THEN ', suspect: no clock check grounds either'
                                ELSE '' END),
                    '; ' ORDER BY e.register_key, e.read_at)
  FROM health.energy_drops e
  GROUP BY e.serial
  UNION ALL
  SELECT 'snapshot_missed', m.serial, m.collector_id, m.endpoint_id, m.host, m.port, m.unit_id,
         m.serial,
         format('no snapshot copied for meter day %s, now replaced on the meter; its clock read '
                || '%s from UTC at %s; at %s:%s unit %s via %s',
                string_agg(m.meter_day::text, ', ' ORDER BY m.meter_day), m.meter_offset,
                m.clock_read_at, m.host, m.port, m.unit_id, m.collector_id)
  FROM health.missed_snapshots m
  GROUP BY m.serial, m.meter_offset, m.clock_read_at, m.endpoint_id, m.host, m.port, m.unit_id,
           m.collector_id
  UNION ALL
  SELECT 'copy_behind', format('%s %s', s.serial, s.store),
         s.collector_id, s.endpoint_id, s.host, s.port, s.unit_id, s.serial,
         format('newest %s entry copied %s, more than %s before the meter''s clock at the last '
                || 'upload (%s); at %s:%s unit %s via %s, profile %s',
                s.store, coalesce(s.newest_entry::text, 'none'), s.behind_after,
                s.meter_at_upload, s.host, s.port, s.unit_id, s.collector_id, s.profile)
  FROM health.copy_stores s
  WHERE s.behind
  UNION ALL
  SELECT 'meter_clock_step', s.serial, NULL, NULL, NULL, NULL, NULL, s.serial,
         string_agg(format('clock moved %s between %s and %s (%s to %s from UTC), at %s:%s unit %s '
                           || 'via %s',
                           s.step, s.previous_read_at, s.read_at, s.previous_meter_offset,
                           s.meter_offset, s.host, s.port, s.unit_id, s.collector_id),
                    '; ' ORDER BY s.read_at)
  FROM health.meter_clock_steps s
  GROUP BY s.serial
  UNION ALL
  SELECT 'meter_clock_far', k.serial, k.collector_id, k.endpoint_id, k.host, k.port, k.unit_id,
         k.serial,
         format('clock %s from UTC at %s, %s from the median of the %s meters on %s; '
                || 'at %s:%s unit %s',
                k.meter_offset, k.read_at, k.from_median, k.collector_meters, k.collector_id,
                k.host, k.port, k.unit_id)
  FROM health.meter_clocks k
  WHERE k.far
  UNION ALL
  SELECT 'copy_failing_polled_slowly', m.serial, m.collector_id, m.endpoint_id, m.host, m.port,
         m.unit_id, m.serial,
         format('copies failing (%s) while polled every %s, less often than %s; at %s:%s unit %s '
                || 'via %s, profile %s',
                concat_ws(', ', 'behind: ' || array_to_string(m.behind_stores, ', '),
                          CASE WHEN m.missed_snapshot_days > 0
                               THEN m.missed_snapshot_days || ' snapshot days missed' END),
                m.expected_interval, t.copy_failing_interval, m.host, m.port, m.unit_id,
                m.collector_id, m.profile)
  FROM health.copy_meters m
  CROSS JOIN health.thresholds t
  WHERE m.polled_slowly;

GRANT SELECT ON TABLE health.problems TO monitor;

CREATE OR REPLACE VIEW health.problem_kinds AS
  SELECT k.kind, k.level, k.meaning, k.action
  FROM (VALUES
    ('collector_silent', 'collector',
     'The collector has not uploaded for longer than expected.',
     'Check that the collector''s computer is on, the collector is running and the site''s '
     || 'internet connection works. It keeps its readings while offline and sends them when '
     || 'it reconnects.'),
    ('backlog_near_capacity', 'collector',
     'The collector''s buffer of readings not yet uploaded is nearly full. Once it is full, '
     || 'new readings are lost.',
     'Restore the collector''s uploads (its internet connection, the store''s address, its '
     || 'token) before the buffer fills.'),
    ('backlog_refused', 'collector',
     'The collector''s buffer was full and it has refused readings since it started: those '
     || 'readings are lost.',
     'Restore its uploads so the buffer drains, and report the loss. The count clears when '
     || 'the collector restarts.'),
    ('backlog_discarded', 'collector',
     'Part of the collector''s buffer could not be read back and was set aside as discarded '
     || 'files: the readings in it have not been uploaded.',
     'Report it to the developers, with the discarded files from the collector''s buffer '
     || 'directory. Do not delete them.'),
    ('backlog_quarantined', 'collector',
     'The store refused batches from the collector, which set them aside in quarantine and '
     || 'will not send them again: their readings have not been stored.',
     'Report it to the developers, with the collector''s log and its quarantine directory. '
     || 'Do not delete them.'),
    ('config_refused', 'collector',
     'The collector refused the configuration the store serves it and keeps polling with the '
     || 'one it had.',
     'Read the reason in the detail and correct the configuration in the registry.'),
    ('clock_unchecked', 'collector',
     'The collector has not checked its clock against a time server recently, so the times '
     || 'of its readings are not confirmed. Reading goes on.',
     'Check that the collector can reach its time server (NTP, UDP port 123) through the '
     || 'site''s network.'),
    ('endpoint_silent', 'endpoint',
     'No meter behind this gateway has been read for several of its intervals.',
     'Check the gateway''s power and network link, then the wiring from it to its meters.'),
    ('endpoint_never_read', 'endpoint',
     'No meter behind this gateway has been read since it came into service.',
     'Check the gateway''s address and port in the registry, its power and network link, and '
     || 'its serial settings.'),
    ('endpoint_closes_connections', 'endpoint',
     'The gateway accepts the collector''s connection and closes it before answering, as a '
     || 'gateway does when another client holds its one connection.',
     'Find what else connects to the gateway. The collector cannot read it while another '
     || 'client holds the connection.'),
    ('endpoint_errors', 'endpoint',
     'Many reads at this gateway fail, though others succeed.',
     'Check the wiring, termination and length of the chain behind the gateway. The detail '
     || 'counts the failed reads by reason.'),
    ('target_silent', 'target',
     'The meter at this address on the chain has not answered for several of its intervals.',
     'Check the meter there: its power, its wiring to the chain and its unit ID.'),
    ('target_never_read', 'target',
     'Nothing has answered at this address on the chain since it came into service.',
     'Check that a meter is installed there, that its unit ID is this one, and that its '
     || 'serial settings match the chain''s.'),
    ('target_identified', 'target',
     'The device at this address has no profile yet, and the product code it reported is one '
     || 'a profile reads.',
     'Set its profile from its probe with admin.profile_target_from_probe, after checking the '
     || 'product code and serial in the detail against the meter.'),
    ('target_unsupported', 'target',
     'The device at this address reported a product code that no profile reads, so it is not '
     || 'polled.',
     'Look the product code up. A model that keeps import and export apart may get a profile; '
     || 'until then nothing is read from it.'),
    ('target_unidentified', 'target',
     'The device at this address answers, but not with a product code at any address a '
     || 'profile names, so it is not polled.',
     'Find out what device is installed there. The detail says what it answered to each '
     || 'identity read.'),
    ('meter_silent', 'meter',
     'The meter''s address answers, but no reading has carried this meter''s serial number for '
     || 'several of its intervals: another meter may answer there now.',
     'Check which meter is installed at the address, and record any replacement in the '
     || 'registry.'),
    ('meter_never_read', 'meter',
     'The meter''s address answers, but no reading has carried this meter''s serial number '
     || 'since it was placed there.',
     'Check which meter is installed at the address, and correct the registry.'),
    ('unregistered_serial', 'meter',
     'Readings carry a serial number the registry does not hold.',
     'Register the meter at the place it is read.'),
    ('misplaced_serial', 'meter',
     'A registered meter is read somewhere other than where the registry places it.',
     'Check where the meter is installed and correct the registry.'),
    ('serial_at_several_places', 'meter',
     'A serial number the registry does not hold is read at more than one place: two meters '
     || 'reporting one serial, one meter reachable two ways, or a meter that moved.',
     'Check the meters at the places in the detail, and register each where it is.'),
    ('firmware_changed', 'meter',
     'The meter reports different software or firmware than it did before.',
     'Confirm the change was meant: an upgrade, or a replaced meter. A meter with new '
     || 'firmware may need its readings checked before they are billed.'),
    ('energy_backwards', 'meter',
     'An energy register read lower than an earlier reading of it. Cumulative energy should '
     || 'never fall.',
     'Check for a reset, a replaced meter or a clock fault before these readings are billed. '
     || 'The detail says whether the collector''s clock was checked at each reading.'),
    ('snapshot_missed', 'meter',
     'A daily snapshot was replaced on the meter before the collector copied it: that day''s '
     || 'snapshot is lost.',
     'Check why the meter was not copied in time: the collector or the chain down, or the '
     || 'meter polled too slowly.'),
    ('meter_clock_step', 'meter',
     'The meter''s clock jumped between two reads.',
     'Check whether someone set the meter''s clock. Entries the meter stored around the step '
     || 'are dated by it.'),
    ('meter_clock_far', 'meter',
     'The meter''s clock is far from those of the other meters on the same collector.',
     'Have the meter''s clock set at the next visit. The entries it stores are dated by it.'),
    ('copy_failing_polled_slowly', 'meter',
     'The entries the meter stores are falling behind or being missed, and it is polled less '
     || 'often than copying them needs.',
     'Shorten the meter''s polling interval in the registry.'),
    ('copy_behind', 'meter_store',
     'The newest entry copied from this store of the meter is older than expected.',
     'Check that the meter is being read and copied. The meter overwrites its oldest entries, '
     || 'and an entry overwritten before it is copied is lost.'),
    ('several_serials_at_place', 'place',
     'Readings at one address carry more than one serial number: a meter replaced, or two '
     || 'meters answering at one address.',
     'Check the meters there. Record a replacement in the registry, and give one of two '
     || 'meters sharing a unit ID a new one.')
  ) AS k (kind, level, meaning, action);

GRANT SELECT ON TABLE health.problem_kinds TO monitor;

-- Set a probed target's profile from its latest probe, as the operator:
-- the one profile whose accept list holds the product code that probe read
-- at that profile's address, from the probe's time, with the target's
-- intervals kept. Refused (22023) when the target is not probed now, has no
-- probe since its current version, or not exactly one profile accepts.
--   SELECT admin.profile_target_from_probe(endpoint_id => 'ep_01', unit_id => 4);
-- contract: central/test/health.sql
CREATE FUNCTION admin.profile_target_from_probe(endpoint_id text, unit_id integer) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
#variable_conflict use_variable
DECLARE
  g record;
  chosen record;
  accepting integer;
  seen text;
BEGIN
  SELECT h.*, lower(h.period) AS since INTO g FROM registry.target_history h
  WHERE (h.endpoint_id, h.unit_id) = (endpoint_id, unit_id) AND h.period @> now();
  IF NOT FOUND OR NOT EXISTS (SELECT FROM health.targets t
                              WHERE (t.endpoint_id, t.unit_id) = (endpoint_id, unit_id)
                                AND t.probed) THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('%s unit %s is not a probed target: in service, with no profile, '
                       || 'on an endpoint in service that we poll', endpoint_id, unit_id);
  END IF;
  SELECT count(*) FILTER (WHERE i.accepted),
         string_agg(format('%s: %s', i.profile, coalesce(i.product_code, 'no product code')),
                    ', ' ORDER BY i.profile)
    INTO accepting, seen
  FROM health.target_identities i
  WHERE (i.endpoint_id, i.unit_id) = (endpoint_id, unit_id) AND i.probed_at >= g.since;
  IF seen IS NULL THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('%s unit %s has no probe since %s', endpoint_id, unit_id, g.since),
      HINT = 'Its collector probes it daily; try again after the next probe.';
  END IF;
  IF accepting <> 1 THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('%s unit %s: %s profiles accept what its latest probe read (%s)',
                       endpoint_id, unit_id, accepting, seen);
  END IF;
  SELECT i.* INTO chosen FROM health.target_identities i
  WHERE (i.endpoint_id, i.unit_id) = (endpoint_id, unit_id) AND i.accepted;
  RETURN admin.change_target(endpoint_id, unit_id, chosen.probed_at, chosen.profile,
                             g.interval_ms, g.retry_ms);
END
$$;

-- migrate:down
-- Forward only. Undo with a new migration.
