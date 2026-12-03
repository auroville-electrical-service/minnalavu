-- migrate:up

-- A gateway that appends the reply's RTU CRC inside a Modbus TCP frame. Every
-- version recorded before this column is false.
ALTER TABLE registry.endpoint_versions
  ADD COLUMN trailing_crc boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT trailing_crc_for_tcp_only CHECK (NOT trailing_crc OR framing = 'tcp');

ALTER TABLE registry.endpoint_versions ALTER COLUMN trailing_crc DROP DEFAULT;

COMMENT ON COLUMN registry.endpoint_versions.trailing_crc IS 'The gateway may append the reply''s RTU CRC, its low byte or both bytes, inside a Modbus TCP frame; the collector then takes a reply without them when they are exactly that CRC. A gateway to check at its panel.';

CREATE OR REPLACE VIEW registry.endpoint_history AS
  SELECT v.endpoint_id, v.valid_from, lead(v.valid_from) OVER w AS valid_to,
         tstzrange(v.valid_from, lead(v.valid_from) OVER w) AS period,
         v.in_service, v.collector_id, v.host, v.port, v.framing, v.polled_by_other_system,
         v.timeout_ms, v.max_timeouts, v.retries, v.busy_backoff_ms,
         v.reconnect_backoff_min_ms, v.reconnect_backoff_max_ms, v.interval_ms,
         v.version_id, v.recorded_at, v.copy, v.retry_ms, v.trailing_crc
  FROM (
    SELECT DISTINCT ON (endpoint_id, valid_from) *
    FROM registry.endpoint_versions
    ORDER BY endpoint_id, valid_from, version_id DESC
  ) v
  WINDOW w AS (PARTITION BY v.endpoint_id ORDER BY v.valid_from);

DROP FUNCTION admin.register_endpoint(text, timestamp with time zone, text, text, integer, registry.framing, boolean, integer, integer, integer, integer, integer, integer, integer, integer, boolean);
DROP FUNCTION admin.change_endpoint(text, timestamp with time zone, text, text, integer, registry.framing, boolean, integer, integer, integer, integer, integer, integer, integer, integer, boolean);

-- Change an endpoint from valid_from, stating its whole state: copy, retry_ms
-- and trailing_crc have no default, so leaving one out cannot change it unseen.
-- contract: central/test/registry.sql
CREATE FUNCTION admin.change_endpoint(endpoint_id text, valid_from timestamp with time zone, collector_id text, host text, port integer, framing registry.framing, polled_by_other_system boolean, timeout_ms integer, max_timeouts integer, retries integer, busy_backoff_ms integer, reconnect_backoff_min_ms integer, reconnect_backoff_max_ms integer, interval_ms integer, retry_ms integer, copy boolean, trailing_crc boolean) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
#variable_conflict use_variable
DECLARE
  v bigint;
BEGIN
  IF NOT EXISTS (SELECT FROM registry.endpoints e WHERE e.id = endpoint_id) THEN
    RAISE EXCEPTION 'endpoint % is not registered', endpoint_id
      USING HINT = 'Register it with admin.register_endpoint.';
  END IF;
  INSERT INTO registry.endpoint_versions
    (endpoint_id, valid_from, in_service, collector_id, host, port, framing,
     polled_by_other_system, timeout_ms, max_timeouts, retries, busy_backoff_ms,
     reconnect_backoff_min_ms, reconnect_backoff_max_ms, interval_ms, retry_ms, copy,
     trailing_crc)
  VALUES
    (endpoint_id, valid_from, true, collector_id, host, port, framing,
     polled_by_other_system, timeout_ms, max_timeouts, retries, busy_backoff_ms,
     reconnect_backoff_min_ms, reconnect_backoff_max_ms, interval_ms, retry_ms, copy,
     trailing_crc)
  RETURNING version_id INTO v;
  PERFORM registry.check_history();
  RETURN v;
END
$$;

COMMENT ON FUNCTION admin.change_endpoint(endpoint_id text, valid_from timestamp with time zone, collector_id text, host text, port integer, framing registry.framing, polled_by_other_system boolean, timeout_ms integer, max_timeouts integer, retries integer, busy_backoff_ms integer, reconnect_backoff_min_ms integer, reconnect_backoff_max_ms integer, interval_ms integer, retry_ms integer, copy boolean, trailing_crc boolean) IS 'An endpoint''s whole state from valid_from: readdress it, move it to another collector, change how it is polled, switch copying on or off, mark a gateway that appends the RTU CRC, or correct an earlier row. interval_ms divides a day.';

-- Register an endpoint and its first version. A new endpoint copies nothing
-- unless copy says so, and is taken not to append a CRC.
-- contract: central/test/registry.sql
CREATE FUNCTION admin.register_endpoint(endpoint_id text, valid_from timestamp with time zone, collector_id text, host text, port integer, framing registry.framing, polled_by_other_system boolean, timeout_ms integer, max_timeouts integer, retries integer, busy_backoff_ms integer, reconnect_backoff_min_ms integer, reconnect_backoff_max_ms integer, interval_ms integer, retry_ms integer, copy boolean DEFAULT false, trailing_crc boolean DEFAULT false) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
BEGIN
  INSERT INTO registry.endpoints (id) VALUES (endpoint_id);
  RETURN admin.change_endpoint(
    endpoint_id, valid_from, collector_id, host, port, framing, polled_by_other_system,
    timeout_ms, max_timeouts, retries, busy_backoff_ms, reconnect_backoff_min_ms,
    reconnect_backoff_max_ms, interval_ms, retry_ms, copy, trailing_crc);
END
$$;

CREATE OR REPLACE FUNCTION admin.retire_endpoint(endpoint_id text, valid_from timestamp with time zone) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
#variable_conflict use_variable
DECLARE
  v bigint;
BEGIN
  INSERT INTO registry.endpoint_versions
    (endpoint_id, valid_from, in_service, collector_id, host, port, framing,
     polled_by_other_system, timeout_ms, max_timeouts, retries, busy_backoff_ms,
     reconnect_backoff_min_ms, reconnect_backoff_max_ms, interval_ms, retry_ms, copy,
     trailing_crc)
  SELECT h.endpoint_id, valid_from, false, h.collector_id, h.host, h.port, h.framing,
         h.polled_by_other_system, h.timeout_ms, h.max_timeouts, h.retries, h.busy_backoff_ms,
         h.reconnect_backoff_min_ms, h.reconnect_backoff_max_ms, h.interval_ms, h.retry_ms,
         h.copy, h.trailing_crc
    FROM registry.endpoint_history h
   WHERE h.endpoint_id = endpoint_id AND h.period @> valid_from AND h.in_service
  RETURNING version_id INTO v;
  IF v IS NULL THEN
    RAISE EXCEPTION 'endpoint % is not in service at %', endpoint_id, valid_from;
  END IF;
  PERFORM registry.check_history();
  RETURN v;
END
$$;

-- An endpoint's trailing_crc, served only when true.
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
             'trailing_crc', CASE WHEN e.trailing_crc THEN true END,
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

-- A gateway marked trailing_crc is a problem of its own, endpoint_trailing_crc:
-- it is read, but should be checked at its panel. Since: when its current run
-- of trailing_crc began.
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
                || 'the collector takes such replies without it; at %s:%s via %s',
                coalesce((SELECT max(x.valid_to) FROM registry.endpoint_history x
                          WHERE x.endpoint_id = e.endpoint_id AND NOT x.trailing_crc
                            AND x.valid_to <= now()),
                         (SELECT min(x.valid_from) FROM registry.endpoint_history x
                          WHERE x.endpoint_id = e.endpoint_id)),
                e.host, e.port, e.collector_id)
  FROM registry.endpoint_history e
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
    ('endpoint_trailing_crc', 'endpoint',
     'The gateway appends the reply''s RTU CRC inside its Modbus TCP replies, which no '
     || 'Modbus TCP client expects. The collector is set to take such replies without it.',
     'Check the gateway''s Modbus TCP / RTU mode at its panel, then clear the mark in the '
     || 'registry (trailing_crc) once its replies are plain.'),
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

-- migrate:down
-- Forward only. Undo with a new migration.
