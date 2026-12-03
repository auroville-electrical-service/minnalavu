-- migrate:up

-- Replies a collector took without the RTU CRC their gateway appended, per
-- unit and day, beside the rest of that day's latency counts. NULL when the
-- collector did not count them.
ALTER TABLE store.latency_days
  ADD COLUMN crc_trimmed bigint CONSTRAINT latency_days_crc_trimmed_check CHECK (crc_trimmed >= 0);

COMMENT ON COLUMN store.latency_days.crc_trimmed IS 'Replies from the unit taken without the RTU CRC its gateway appended inside the Modbus TCP frame, at an endpoint marked trailing_crc; NULL when the collector did not count them.';

-- A latency entry's fields, with its optional late counts and CRC trims.
-- contract: central/test/schema.sql
CREATE OR REPLACE FUNCTION store.check_latency_day(v jsonb, path text) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
  e record;
BEGIN
  PERFORM store.check_object(v, path, ARRAY[
    'endpoint', 'unit_id', 'date', 'poller_started_at', 'buckets_version', 'retries',
    'timeouts', 'max_ms', 'buckets'], ARRAY['late', 'crc_trimmed']);
  PERFORM store.check_object(v -> 'endpoint', path || '.endpoint', ARRAY['host', 'port']);
  PERFORM store.check_string(v -> 'endpoint' -> 'host', path || '.endpoint.host', 2147483647);
  PERFORM store.check_integer(v -> 'endpoint' -> 'port', path || '.endpoint.port', 1, 65535);
  PERFORM store.check_integer(v -> 'unit_id', path || '.unit_id', 1, 247);
  PERFORM store.check_date(v -> 'date', path || '.date');
  PERFORM store.check_time(v -> 'poller_started_at', path || '.poller_started_at', 6,
                           'microseconds');
  PERFORM store.check_count(v -> 'buckets_version', path || '.buckets_version', 1);
  PERFORM store.check_count(v -> f, path || '.' || f, 0)
    FROM unnest(ARRAY['retries', 'timeouts']) f;
  IF v -> 'max_ms' <> 'null'::jsonb THEN
    PERFORM store.check_count(v -> 'max_ms', path || '.max_ms', 0);
  END IF;
  PERFORM store.check_array(v -> 'buckets', path || '.buckets', 2, 2147483647);
  FOR e IN SELECT value, ordinality - 1 AS i FROM jsonb_array_elements(v -> 'buckets') WITH ORDINALITY LOOP
    PERFORM store.check_count(e.value, format('%s.buckets[%s]', path, e.i), 0);
  END LOOP;
  IF v ? 'late' THEN
    PERFORM store.check_late(v -> 'late', path || '.late');
  END IF;
  IF v ? 'crc_trimmed' THEN
    PERFORM store.check_count(v -> 'crc_trimmed', path || '.crc_trimmed', 0);
  END IF;
END
$$;

DROP FUNCTION store.batch_latency_days(jsonb);

-- A checked batch's latency entries as rows; none when it carries none.
CREATE FUNCTION store.batch_latency_days(b jsonb) RETURNS TABLE(endpoint_host text, endpoint_port integer, unit_id smallint, day date, poller_started_at timestamp with time zone, buckets_version bigint, retries bigint, timeouts bigint, max_ms bigint, buckets bigint[], late_data bigint, late_exceptions jsonb, crc_trimmed bigint)
    LANGUAGE sql STABLE
    AS $$
  SELECT l -> 'endpoint' ->> 'host', (l -> 'endpoint' ->> 'port')::numeric::integer,
         (l ->> 'unit_id')::numeric::smallint, (l ->> 'date')::date,
         (l ->> 'poller_started_at')::timestamptz, (l ->> 'buckets_version')::numeric::bigint,
         (l ->> 'retries')::numeric::bigint, (l ->> 'timeouts')::numeric::bigint,
         (l ->> 'max_ms')::numeric::bigint,
         ARRAY(SELECT (n #>> '{}')::numeric::bigint
               FROM jsonb_array_elements(l -> 'buckets') WITH ORDINALITY q(n, i) ORDER BY i),
         (l -> 'late' ->> 'data')::numeric::bigint,
         CASE WHEN l ? 'late' THEN coalesce(
           (SELECT jsonb_object_agg(x.key, (x.value #>> '{}')::numeric::bigint)
            FROM jsonb_each(l -> 'late' -> 'exceptions') x),
           '{}') END,
         (l ->> 'crc_trimmed')::numeric::bigint
  FROM jsonb_array_elements(coalesce(b -> 'latency', '[]')) l
$$;

-- A latency entry's CRC trims are stored, and a resend that differs in them
-- is a conflict.
-- contract: central/test/latency.sql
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

-- A gateway marked trailing_crc is a problem of its own, endpoint_trailing_crc:
-- it is read, but should be checked at its panel. Since: when its current run
-- of trailing_crc began. Its detail says when the collector last took a reply
-- without its CRC there since the mark, and how many that day; or, if none,
-- the first day since the mark its units answered with trims counted: then
-- the mark may be cleared.
-- contract: central/test/collector_config.sql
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
  SELECT 'endpoint_trailing_crc', e.endpoint_id, e.collector_id, e.endpoint_id, e.host, e.port,
         NULL, NULL,
         format('appends the reply''s RTU CRC inside the Modbus TCP frame, marked so since %s; '
                || 'the collector takes such replies without it%s; at %s:%s via %s',
                m.since,
                CASE WHEN t.last_day IS NULL AND t.first_day IS NULL
                     THEN ', and has not counted them since'
                     WHEN t.last_day IS NULL
                     THEN format(', and took none on any day its units answered since %s: '
                                 || 'its replies may be plain now', t.first_day)
                     ELSE format(', %s on %s, the last day it took one',
                                 (SELECT sum(d.crc_trimmed) FROM store.latency_days d
                                  WHERE (d.collector_id, d.endpoint_host, d.endpoint_port)
                                        = (e.collector_id, e.host, e.port)
                                    AND d.day = t.last_day),
                                 t.last_day)
                END,
                e.host, e.port, e.collector_id)
  FROM registry.endpoint_history e
  CROSS JOIN LATERAL (
    SELECT coalesce((SELECT max(x.valid_to) FROM registry.endpoint_history x
                     WHERE x.endpoint_id = e.endpoint_id AND NOT x.trailing_crc
                       AND x.valid_to <= now()),
                    (SELECT min(x.valid_from) FROM registry.endpoint_history x
                     WHERE x.endpoint_id = e.endpoint_id)) AS since
  ) m
  CROSS JOIN LATERAL (
    SELECT min(d.day) FILTER (WHERE (SELECT sum(n) FROM unnest(d.buckets) n) > 0) AS first_day,
           max(d.day) FILTER (WHERE d.crc_trimmed > 0) AS last_day
    FROM store.latency_days d
    WHERE (d.collector_id, d.endpoint_host, d.endpoint_port) = (e.collector_id, e.host, e.port)
      AND d.day >= (m.since AT TIME ZONE 'UTC')::date
      AND d.crc_trimmed IS NOT NULL
  ) t
  WHERE e.in_service AND e.trailing_crc AND e.period @> now()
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

-- migrate:down
-- Forward only. Undo with a new migration.
