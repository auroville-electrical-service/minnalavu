-- migrate:up

-- The UTC offset each Elite 500 is set to, as the meter gives it: a clock
-- write to a 500 carries UTC, and the meter adds this.
SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '1min';

-- Each read of a meter's UTC offset, answered or not. Keyed by where and when
-- the collector read it. A meter that answered is not asked again, unless an
-- operator has it asked: the latest row with an offset is the one to go by.
-- contract: central/test/utc_offsets.sql
CREATE TABLE store.utc_offset_reads (
  collector_id text NOT NULL REFERENCES store.collectors (id),
  endpoint_host text NOT NULL,
  endpoint_port integer NOT NULL,
  unit_id smallint NOT NULL,
  read_at timestamptz NOT NULL,
  meter_serial text NOT NULL,
  utc_offset_s integer,
  reason store.missed_reason,
  exception_code smallint,
  detail text,
  batch_id uuid NOT NULL REFERENCES store.batches (batch_id),
  PRIMARY KEY (collector_id, endpoint_host, endpoint_port, unit_id, read_at),
  CONSTRAINT utc_offset_reads_answer CHECK ((utc_offset_s IS NULL) = (reason IS NOT NULL)),
  CONSTRAINT utc_offset_reads_exception_code
  CHECK ((reason IS NOT DISTINCT FROM 'exception') = (exception_code IS NOT NULL)),
  CONSTRAINT utc_offset_reads_detail CHECK (reason IS NOT NULL OR detail IS NULL)
);

COMMENT ON COLUMN store.utc_offset_reads.read_at IS 'The collector''s clock when the read ended; see the batch''s clock_source.';

COMMENT ON COLUMN store.utc_offset_reads.utc_offset_s IS 'Seconds ahead of UTC, as the meter gave it, unchecked; NULL when it was not read.';

COMMENT ON COLUMN store.utc_offset_reads.reason IS 'Why it was not read, NULL when it was.';

CREATE INDEX utc_offset_reads_batch_id_idx ON store.utc_offset_reads USING btree (batch_id);

CREATE INDEX utc_offset_reads_meter_serial_read_at_idx ON store.utc_offset_reads USING btree (meter_serial, read_at DESC);

CREATE TRIGGER refuse_change BEFORE UPDATE OR DELETE ON store.utc_offset_reads
FOR EACH ROW EXECUTE FUNCTION store.refuse_change();

CREATE TRIGGER refuse_truncate BEFORE TRUNCATE ON store.utc_offset_reads
FOR EACH STATEMENT EXECUTE FUNCTION store.refuse_change();

-- A checked batch's UTC offset reads as rows; none when it carries none.
CREATE FUNCTION store.batch_utc_offset_reads(b jsonb) RETURNS TABLE (endpoint_host text, endpoint_port integer, unit_id smallint, read_at timestamptz, meter_serial text, utc_offset_s integer, reason store.missed_reason, exception_code smallint, detail text)
LANGUAGE sql STABLE
AS $$
  SELECT o -> 'endpoint' ->> 'host', (o -> 'endpoint' ->> 'port')::numeric::integer,
         (o ->> 'unit_id')::numeric::smallint, (o ->> 'read_at')::timestamptz,
         o ->> 'meter_serial', (o ->> 'utc_offset_s')::numeric::integer,
         (o ->> 'reason')::store.missed_reason, (o ->> 'exception_code')::numeric::smallint,
         o ->> 'detail'
  FROM jsonb_array_elements(coalesce(b -> 'utc_offset_reads', '[]')) o
$$;

-- A UTC offset read's fields: an offset or a reason, never both. The reasons
-- are a clock write's, and the offset any 32-bit number, since a meter set to
-- a wrong one is what the read is for.
-- contract: central/test/schema.sql
CREATE FUNCTION store.check_utc_offset_read(v jsonb, path text) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM store.check_object(v, path, ARRAY[
    'endpoint', 'unit_id', 'meter_serial', 'read_at', 'utc_offset_s', 'reason',
    'exception_code', 'detail']);
  PERFORM store.check_object(v -> 'endpoint', path || '.endpoint', ARRAY['host', 'port']);
  PERFORM store.check_string(v -> 'endpoint' -> 'host', path || '.endpoint.host', 2147483647);
  PERFORM store.check_integer(v -> 'endpoint' -> 'port', path || '.endpoint.port', 1, 65535);
  PERFORM store.check_integer(v -> 'unit_id', path || '.unit_id', 1, 247);
  PERFORM store.check_string(v -> 'meter_serial', path || '.meter_serial', 2147483647);
  PERFORM store.check_time(v -> 'read_at', path || '.read_at', 6, 'microseconds');
  IF v -> 'reason' = 'null'::jsonb THEN
    PERFORM store.check_integer(v -> 'utc_offset_s', path || '.utc_offset_s', -2147483648, 2147483647);
  ELSE
    PERFORM store.check_enum(v -> 'reason', path || '.reason',
      ARRAY(SELECT r::text FROM unnest(enum_range(NULL::store.missed_reason)) r
            WHERE r NOT IN ('invalid_request', 'unreachable', 'decode', 'profile_mismatch')));
    IF v -> 'utc_offset_s' <> 'null'::jsonb THEN
      PERFORM store.reject(path || '.utc_offset_s', 'must be null when there is a reason');
    END IF;
  END IF;
  IF v ->> 'reason' = 'exception' THEN
    PERFORM store.check_integer(v -> 'exception_code', path || '.exception_code', 1, 255);
  ELSIF v -> 'exception_code' <> 'null'::jsonb THEN
    PERFORM store.reject(path || '.exception_code', 'must be null unless reason is exception');
  END IF;
  IF v -> 'detail' <> 'null'::jsonb THEN
    IF v -> 'reason' = 'null'::jsonb THEN
      PERFORM store.reject(path || '.detail', 'must be null when the offset was read');
    END IF;
    PERFORM store.check_string(v -> 'detail', path || '.detail', 200);
  END IF;
END
$$;

-- As before, with the UTC offset reads.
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
          'fill_results', 'probe_reads', 'clock_writes', 'utc_offset_reads']);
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

  IF b ? 'clock_writes' THEN
    PERFORM store.check_array(b -> 'clock_writes', 'batch.clock_writes', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'clock_writes') WITH ORDINALITY LOOP
      PERFORM store.check_clock_write(e.value, format('batch.clock_writes[%s]', e.i));
    END LOOP;
  END IF;

  IF b ? 'utc_offset_reads' THEN
    PERFORM store.check_array(b -> 'utc_offset_reads', 'batch.utc_offset_reads', 0, 2147483647);
    FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(b -> 'utc_offset_reads') WITH ORDINALITY LOOP
      PERFORM store.check_utc_offset_read(e.value, format('batch.utc_offset_reads[%s]', e.i));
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

-- As before, with the UTC offset reads.
-- contract: central/test/ingest.sql, central/test/utc_offsets.sql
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
  clock_writes_in integer;
  clock_writes_new integer;
  clock_writes_conflicting integer;
  offsets_in integer;
  offsets_new integer;
  offsets_conflicting integer;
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
  PERFORM store.check_clock_write_reads(b);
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
  clock_writes_in := coalesce(jsonb_array_length(b -> 'clock_writes'), 0);
  offsets_in := coalesce(jsonb_array_length(b -> 'utc_offset_reads'), 0);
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
    JOIN store.profile_registers sq
      ON (sq.profile, sq.version, sq.register_key) = (s.profile, s.profile_version, s.register_key)
    JOIN store.profile_registers rq
      ON (rq.profile, rq.version, rq.register_key) = (r.profile, r.profile_version, r.register_key)
    WHERE (s.value::text, s.profile, sq.unit, sq.kind, s.endpoint_host, s.endpoint_port,
           s.unit_id, s.product_code)
          IS DISTINCT FROM
          (r.value::text, r.profile, rq.unit, rq.kind, r.endpoint_host, r.endpoint_port,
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
       timeouts, max_ms, buckets, late_data, late_exceptions, crc_trimmed, collector_id,
       batch_id)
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
         s.late_exceptions, s.crc_trimmed)
        IS DISTINCT FROM
        (l.buckets_version, l.retries, l.timeouts, l.max_ms, l.buckets, l.late_data,
         l.late_exceptions, l.crc_trimmed);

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
    JOIN store.profile_stored sq
      ON (sq.profile, sq.version, sq.store, sq.register_key)
         = (s.profile, s.profile_version, s.store, s.register_key)
    JOIN store.profile_stored eq
      ON (eq.profile, eq.version, eq.store, eq.register_key)
         = (e.profile, e.profile_version, e.store, e.register_key)
    WHERE (s.value::text, s.interval_s, s.profile, sq.unit, sq.kind, s.product_code)
          IS DISTINCT FROM
          (e.value::text, e.interval_s, e.profile, eq.unit, eq.kind, e.product_code)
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
    WHERE (s.meter_serial, s.profile, s.meter_time)
          IS DISTINCT FROM (m.meter_serial, m.profile, m.meter_time)
  ), kept AS (
    INSERT INTO store.meter_clock_read_conflicts
      (endpoint_host, endpoint_port, unit_id, collector_at, meter_serial, profile,
       profile_version, meter_time, collector_id, batch_id, received_at)
    SELECT d.*, caller, id, now() FROM differing d
    ON CONFLICT DO NOTHING
  )
  SELECT count(*) INTO meter_clocks_conflicting FROM differing;

  -- After the meter-clock reads, which each write names.
  WITH inserted AS (
    INSERT INTO store.clock_writes
      (endpoint_host, endpoint_port, unit_id, sent_at, meter_serial, kind, written, reason,
       exception_code, detail, read_before_at, read_after_at, collector_id, batch_id)
    SELECT w.*, caller, id FROM store.batch_clock_writes(b) w
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, sent_at) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO clock_writes_new FROM inserted;

  -- Counted, not kept, as clock checks: the stored write stands.
  SELECT count(*) INTO clock_writes_conflicting
  FROM store.batch_clock_writes(b) w
  JOIN store.clock_writes s USING (endpoint_host, endpoint_port, unit_id, sent_at)
  WHERE s.collector_id = caller
    AND (s.meter_serial, s.kind, s.written, s.reason, s.exception_code, s.detail,
         s.read_before_at, s.read_after_at)
        IS DISTINCT FROM
        (w.meter_serial, w.kind, w.written, w.reason, w.exception_code, w.detail,
         w.read_before_at, w.read_after_at);

  WITH inserted AS (
    INSERT INTO store.utc_offset_reads
      (endpoint_host, endpoint_port, unit_id, read_at, meter_serial, utc_offset_s, reason,
       exception_code, detail, collector_id, batch_id)
    SELECT o.*, caller, id FROM store.batch_utc_offset_reads(b) o
    ON CONFLICT (collector_id, endpoint_host, endpoint_port, unit_id, read_at) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO offsets_new FROM inserted;

  -- Counted, not kept, as clock checks: the stored read stands.
  SELECT count(*) INTO offsets_conflicting
  FROM store.batch_utc_offset_reads(b) o
  JOIN store.utc_offset_reads s USING (endpoint_host, endpoint_port, unit_id, read_at)
  WHERE s.collector_id = caller
    AND (s.meter_serial, s.utc_offset_s, s.reason, s.exception_code, s.detail)
        IS DISTINCT FROM
        (o.meter_serial, o.utc_offset_s, o.reason, o.exception_code, o.detail);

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
    'clock_writes', jsonb_build_object(
      'received', clock_writes_in,
      'inserted', clock_writes_new,
      'duplicate', clock_writes_in - clock_writes_new - clock_writes_conflicting,
      'conflicting', clock_writes_conflicting),
    'utc_offset_reads', jsonb_build_object(
      'received', offsets_in,
      'inserted', offsets_new,
      'duplicate', offsets_in - offsets_new - offsets_conflicting,
      'conflicting', offsets_conflicting),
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

-- migrate:down
-- Forward only. Undo with a new migration.
