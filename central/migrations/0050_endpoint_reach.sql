-- migrate:up

-- Per endpoint silent or erroring: whether it is silent (every expected unit
-- silent, its collector not), erroring (in health.endpoints, and not silent),
-- closing (its last missed read within the lookback found the connection
-- closed before a byte, nothing read since), and unreachable (any of those
-- but erroring alone, or erroring with at least endpoint_unreachable_share
-- of its reads missed as unreachable), with what each is judged by. Every
-- step is computed once: inlined, the planner joined targets to collectors
-- row by row.
-- contract: central/test/health.sql
CREATE VIEW health.endpoint_reach AS
  WITH collectors AS MATERIALIZED (SELECT collector_id, silent FROM health.collectors),
  targets AS MATERIALIZED (
    SELECT g.*, coalesce(g.last_reading_at >= g.in_service_since, false) AS was_read
    FROM health.targets g
  ),
  silent AS MATERIALIZED (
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
  erroring AS MATERIALIZED (
    SELECT e.* FROM health.endpoints e
    WHERE e.erroring AND NOT EXISTS (SELECT FROM silent s WHERE s.endpoint_id = e.endpoint_id)
  ),
  either AS MATERIALIZED (
    SELECT endpoint_id, collector_id, host, port FROM silent
    UNION ALL
    SELECT endpoint_id, collector_id, host, port FROM erroring
  ),
  closing AS MATERIALIZED (
    SELECT p.endpoint_id, m.read_at AS closed_at, r.read_at AS last_reading_at
    FROM either p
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
  SELECT p.endpoint_id, p.collector_id, p.host, p.port,
         s.endpoint_id IS NOT NULL AS silent, s.units, s.last_reading_at, s.last_missed_read_at,
         s.expected_interval,
         e.endpoint_id IS NOT NULL AS erroring, e.readings, e.missed_reads, e.failed_reads,
         e.error_rate, e.missed_by_reason,
         k.endpoint_id IS NOT NULL AS closing, k.closed_at,
         k.last_reading_at AS closing_last_reading_at, t.lookback,
         s.endpoint_id IS NOT NULL OR k.endpoint_id IS NOT NULL
           OR coalesce(coalesce((e.missed_by_reason ->> 'unreachable')::numeric, 0)
                       >= t.endpoint_unreachable_share * (e.readings + e.missed_reads), false)
           AS unreachable
  FROM either p
  CROSS JOIN health.thresholds t
  LEFT JOIN silent s ON s.endpoint_id = p.endpoint_id
  LEFT JOIN erroring e ON e.endpoint_id = p.endpoint_id
  LEFT JOIN closing k ON k.endpoint_id = p.endpoint_id;

GRANT SELECT ON TABLE health.endpoint_reach TO monitor;

-- A copied meter, and whether its endpoint is unreachable in health.endpoint_reach.
-- contract: central/test/health.sql
CREATE OR REPLACE VIEW health.copy_meters AS
  WITH t AS (SELECT collector_silent_after, meter_silent_intervals, backlog_near_capacity, lookback, set_at, endpoint_error_rate, snapshot_missed_margin, history_behind_after, snapshot_behind_after_elite_500, load_survey_behind_after_elite_440, load_survey_behind_after_elite_500, meter_clock_step_after, meter_clock_far_after, copy_failing_interval FROM health.thresholds),
  unreachable AS MATERIALIZED (SELECT endpoint_id FROM health.endpoint_reach WHERE unreachable),
  behind AS (
    SELECT serial, endpoint_id, unit_id, array_agg(store ORDER BY store) AS stores
    FROM health.copy_stores WHERE behind
    GROUP BY serial, endpoint_id, unit_id
  ),
  missed AS (
    SELECT serial, endpoint_id, unit_id, count(*) AS days
    FROM health.missed_snapshots
    GROUP BY serial, endpoint_id, unit_id
  ),
  k AS (
    SELECT k.serial, k.endpoint_id, k.unit_id, k.collector_id, k.host, k.port, k.profile,
           coalesce(g.interval_ms, e.interval_ms) * interval '1 millisecond' AS expected_interval,
           b.stores AS behind_stores, coalesce(m.days, 0) AS missed_snapshot_days
    FROM health.copy_targets k
    JOIN registry.target_history g
      ON (g.endpoint_id, g.unit_id) = (k.endpoint_id, k.unit_id) AND g.period @> now()
    JOIN registry.endpoint_history e ON e.endpoint_id = k.endpoint_id AND e.period @> now()
    LEFT JOIN behind b ON (b.serial, b.endpoint_id, b.unit_id) = (k.serial, k.endpoint_id, k.unit_id)
    LEFT JOIN missed m ON (m.serial, m.endpoint_id, m.unit_id) = (k.serial, k.endpoint_id, k.unit_id)
    WHERE k.serial IS NOT NULL
  )
  SELECT k.*, k.behind_stores IS NOT NULL OR k.missed_snapshot_days > 0 AS failing,
         (k.behind_stores IS NOT NULL OR k.missed_snapshot_days > 0)
           AND k.expected_interval > t.copy_failing_interval AS polled_slowly,
         EXISTS (SELECT FROM unreachable u WHERE u.endpoint_id = k.endpoint_id)
           AS endpoint_unreachable
  FROM k
  CROSS JOIN t;

-- The problems, with the endpoints judged by health.endpoint_reach.
-- contract: central/test/health.sql
CREATE OR REPLACE VIEW health.problems AS
  WITH collectors AS MATERIALIZED (SELECT * FROM health.collectors),
  targets AS MATERIALIZED (
    SELECT g.*, coalesce(g.last_reading_at >= g.in_service_since, false) AS was_read
    FROM health.targets g
  ),
  reach AS MATERIALIZED (SELECT * FROM health.endpoint_reach),
  silent_endpoints AS (
    SELECT endpoint_id, collector_id, host, port, units, last_reading_at, last_missed_read_at,
           expected_interval
    FROM reach WHERE silent
  ),
  erroring_endpoints AS (
    SELECT endpoint_id, collector_id, host, port, readings, missed_reads, failed_reads, error_rate,
           missed_by_reason
    FROM reach WHERE erroring
  ),
  closing AS (
    SELECT endpoint_id, collector_id, host, port, closed_at,
           closing_last_reading_at AS last_reading_at, lookback
    FROM reach WHERE closing
  ),
  unreachable AS (SELECT endpoint_id FROM reach WHERE unreachable),
  behind_unreachable AS MATERIALIZED (
    SELECT m.endpoint_id,
           format('; copies failing at %s of its meters, snapshot days missed: %s',
                  count(*), sum(m.missed_snapshot_days)) AS note
    FROM health.copy_meters m
    JOIN unreachable u USING (endpoint_id)
    WHERE m.failing
    GROUP BY m.endpoint_id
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
                e.host, e.port, e.collector_id) || coalesce(b.note, '')
  FROM silent_endpoints e
  LEFT JOIN behind_unreachable b USING (endpoint_id)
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
                e.host, e.port, e.collector_id) || coalesce(b.note, '')
  FROM closing e
  LEFT JOIN behind_unreachable b USING (endpoint_id)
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
    AND NOT EXISTS (SELECT FROM unreachable e WHERE e.endpoint_id = g.endpoint_id)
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
    AND NOT EXISTS (SELECT FROM unreachable e WHERE e.endpoint_id = p.endpoint_id)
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
    AND NOT EXISTS (SELECT FROM unreachable u WHERE u.endpoint_id = m.endpoint_id)
  UNION ALL
  SELECT 'endpoint_errors', e.endpoint_id, e.collector_id, e.endpoint_id, e.host, e.port, NULL,
         NULL,
         format('%s of %s reads failed (%s%%) within %s, missed by reason %s, at %s:%s via %s',
                e.failed_reads, e.readings + e.missed_reads, round(e.error_rate * 100, 2),
                t.lookback, e.missed_by_reason, e.host, e.port, e.collector_id) || coalesce(b.note, '')
  FROM erroring_endpoints e
  CROSS JOIN health.thresholds t
  LEFT JOIN behind_unreachable b USING (endpoint_id)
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
  WHERE NOT EXISTS (SELECT FROM unreachable u WHERE u.endpoint_id = m.endpoint_id)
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
    AND NOT EXISTS (SELECT FROM unreachable u WHERE u.endpoint_id = s.endpoint_id)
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
  WHERE m.polled_slowly
    AND NOT EXISTS (SELECT FROM unreachable u WHERE u.endpoint_id = m.endpoint_id);

GRANT SELECT ON TABLE health.problems TO monitor;

DROP VIEW health.unreachable_endpoints, health.closing_endpoints, health.erroring_endpoints,
  health.silent_endpoints;

-- migrate:down
-- Forward only. Undo with a new migration.
