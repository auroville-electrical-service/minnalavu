-- Targets with no profile: probed, not polled. What the store makes of
-- their probe reads (health.target_identities, health.probed_targets), the
-- problems they raise, the config that serves them, and setting a profile
-- from a probe. Probe reads are inserted directly, with times relative to
-- now(), as health.sql inserts readings.

\ir lib/assert.sql
\ir lib/reported.sql
\ir lib/problems.sql

BEGIN;

SELECT admin.set_health_thresholds(
  collector_silent_after => '1 hour',
  meter_silent_intervals => 4, backlog_near_capacity => 0.8, lookback => '1 day',
  endpoint_error_rate => 0.05, snapshot_missed_margin => '1 hour',
  history_behind_after => '62 days', snapshot_behind_after_elite_500 => '14 days',
  load_survey_behind_after_elite_440 => '7 days', load_survey_behind_after_elite_500 => '30 days',
  meter_clock_step_after => '5 minutes', meter_clock_far_after => '15 minutes',
  copy_failing_interval => '30 minutes',
  endpoint_unreachable_share => 0.5
);

SELECT admin.create_collector('sqlp_a');

SELECT admin.set_copy_window(
  collector_id => 'sqlp_a', valid_from => now() - interval '3 days',
  start_time => '02:00', end_time => '05:00'
);

SELECT admin.register_endpoint(
  endpoint_id => 'sqlp_ep', valid_from => now() - interval '3 days', collector_id => 'sqlp_a',
  host => '10.0.0.1', port => 502, framing => 'tcp', polled_by_other_system => false,
  timeout_ms => 5000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
  reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000, interval_ms => 900000,
  retry_ms => 1800000, copy => false
);

-- A batch received 5 minutes ago, so the collector is not silent.
CREATE TEMP TABLE batch (id uuid);
INSERT INTO batch VALUES (gen_random_uuid());
INSERT INTO store.batches
SELECT id, 'sqlp_a', now() - interval '5 minutes', 'ntp', now(), 0, 0
FROM batch;
INSERT INTO store.uploads
(
  batch_id, collector_id, received_at, sent_at, backlog_events, backlog_bytes, backlog_batches,
  backlog_oldest, backlog_max_bytes, backlog_refused, backlog_discarded_files,
  backlog_quarantined, readings_inserted, readings_duplicate, readings_conflicting,
  missed_reads_inserted, missed_reads_duplicate, stored_entries_inserted,
  stored_entries_duplicate, stored_entries_conflicting, meter_clock_reads_inserted,
  meter_clock_reads_duplicate, meter_clock_reads_conflicting
)
SELECT
  id, 'sqlp_a', now() - interval '5 minutes', now() - interval '5 minutes', 0, 0, 0, null,
  1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
FROM batch;

-- Unit 1, a profiled meter read 5 minutes ago, keeps the endpoint from silence.
SELECT pg_temp.reported('SQLP-0001');
SELECT admin.register_target(
  endpoint_id => 'sqlp_ep', unit_id => 1,
  valid_from => now() - interval '3 days', profile => 'elite_440', interval_ms => null,
  retry_ms => null
);
INSERT INTO store.readings
SELECT
  'SQLP-0001', 'active_energy_import', now() - interval '5 minutes', 1.0, 'elite_440',
  '10.0.0.1', 502, 1, 'sqlp_a', id, 'ELITE440-445', 3
FROM batch;

-- Units 4 to 10 have no profile; unit 9 came into service an hour ago, the
-- others three days ago.
SELECT
  admin.register_target(
    endpoint_id => 'sqlp_ep', unit_id => u,
    valid_from => now() - CASE WHEN u = 9 THEN interval '1 hour' ELSE interval '3 days' END,
    profile => null, interval_ms => null, retry_ms => null
  )
FROM generate_series(4, 10) u;

-- One probe read of unit `unit`, `ago`: words, or a reason and exception code.
CREATE FUNCTION pg_temp.probe(
  unit integer, ago interval, profile text,
  identity_check store.identity_check, words integer[],
  reason store.missed_reason, code integer
)
RETURNS void
LANGUAGE sql AS $$
  INSERT INTO store.probe_reads
  SELECT '10.0.0.1', 502, unit, now() - ago, profile,
         (SELECT max(v.version) FROM store.profile_versions v WHERE v.profile = probe.profile),
         identity_check, words, reason, code,
         NULL, 'sqlp_a', id
  FROM batch
$$;

-- ASCII text as words, two bytes each, high first, padded with a NUL.
CREATE FUNCTION pg_temp.words(text text) RETURNS integer[]
LANGUAGE sql AS $$
  SELECT array_agg((get_byte(b, i) << 8) | CASE WHEN i + 1 < length(b) THEN get_byte(b, i + 1)
                                                 ELSE 0 END ORDER BY i)
  FROM (SELECT convert_to(text, 'UTF8') AS b) x, generate_series(0, length(b) - 1, 2) i
$$;

-- Unit 4: a 440, its product code read with leading spaces and trailing
-- NULs; the 500's address gave the gateway's 0B.
SELECT pg_temp.probe(
  4, '1 hour', 'elite_440', 'product_code',
  pg_temp.words('  ELITE440-445') || ARRAY[0, 0], null, null
);
SELECT pg_temp.probe(4, '1 hour', 'elite_440', 'serial', pg_temp.words('SIM-4450'), null, null);
SELECT pg_temp.probe(4, '1 hour', 'elite_500', 'product_code', null, 'exception', 11);
-- Unit 5: a 440 variant no profile accepts.
SELECT pg_temp.probe(
  5, '1 hour', 'elite_440', 'product_code', pg_temp.words('ELITE440-443'),
  null, null
);
SELECT pg_temp.probe(5, '1 hour', 'elite_440', 'serial', pg_temp.words('SIM-4430'), null, null);
-- Unit 6: answers, with exception 02, at every address.
SELECT pg_temp.probe(6, '1 hour', 'elite_440', 'product_code', null, 'exception', 2);
SELECT pg_temp.probe(6, '1 hour', 'elite_500', 'product_code', null, 'exception', 2);
-- Unit 7: identified two days ago, but nothing answered its latest probe.
SELECT pg_temp.probe(
  7, '2 days', 'elite_440', 'product_code', pg_temp.words('ELITE440-445'),
  null, null
);
SELECT pg_temp.probe(7, '1 hour', 'elite_440', 'product_code', null, 'exception', 11);
SELECT pg_temp.probe(7, '1 hour', 'elite_500', 'product_code', null, 'timeout', null);
-- Unit 8 and unit 9: never probed. Unit 10: a serial that is not printable.
SELECT pg_temp.probe(
  10, '1 hour', 'elite_440', 'product_code', pg_temp.words('ELITE440-446'),
  null, null
);
SELECT pg_temp.probe(10, '1 hour', 'elite_440', 'serial', ARRAY[1, 2], null, null);

SELECT pg_temp.is(
  (SELECT
    string_agg(
      format('%s %s %s %s', unit_id, expected, probed, silent), '; '
      ORDER BY unit_id
    )
  FROM health.targets
  WHERE endpoint_id = 'sqlp_ep'),
  '1 t f f; 4 f t f; 5 f t f; 6 f t f; 7 f t f; 8 f t f; 9 f t f; 10 f t f',
  'a target with no profile is probed, not expected to give readings, and never silent'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '%s %s %s %s %s %s', unit_id, profile,
      coalesce(product_code, 'NULL'), coalesce(serial, 'NULL'), accepted,
      answered
    ), '; ' ORDER BY unit_id, profile)
  FROM health.target_identities
  WHERE endpoint_id = 'sqlp_ep'),
  '4 elite_440 ELITE440-445 SIM-4450 t t; 4 elite_500 NULL NULL f f; '
  || '5 elite_440 ELITE440-443 SIM-4430 f t; '
  || '6 elite_440 NULL NULL f t; 6 elite_500 NULL NULL f t; '
  || '7 elite_440 NULL NULL f f; 7 elite_500 NULL NULL f f; '
  || '10 elite_440 ELITE440-446 NULL t t',
  'per probed target and profile, its latest probe''s text read as the collector reads it, '
  || 'whether the profile accepts the code, and whether the unit answered: 0A and 0B are the '
  || 'gateway''s, any other exception is the unit''s'
);

SELECT pg_temp.is(
  (
    SELECT reads FROM health.target_identities
    WHERE (endpoint_id, unit_id, profile) = ('sqlp_ep', 7, 'elite_500')
  ),
  '{"product_code": {"reason": "timeout"}}'::jsonb,
  'and each read as it came'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', unit_id, coalesce(verdict, 'NULL')), '; ' ORDER BY unit_id)
    FROM health.probed_targets
    WHERE endpoint_id = 'sqlp_ep'
  ),
  '4 identified; 5 unsupported; 6 unidentified; 7 unanswered; 8 NULL; 9 NULL; 10 identified',
  'each probed target''s verdict is its latest probe''s, NULL before its first'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', unit_id, kind), '; ' ORDER BY unit_id)
    FROM health.problems
    WHERE endpoint_id = 'sqlp_ep'
  ),
  '4 target_identified; 5 target_unsupported; 6 target_unidentified; 7 target_never_read; '
  || '8 target_never_read; 10 target_identified',
  'a probed target raises its verdict, or target_never_read when nothing answered or no probe '
  || 'came in its first day; the profiled meter beside them raises nothing'
);

SELECT
  pg_temp.is(
    pg_temp.keys(k, s), 'sqlp_a/sqlp_ep/10.0.0.1:502/' || u || '/-',
    format('%s names its target and no serial', k)
  )
FROM (
  VALUES ('target_identified', 'sqlp_ep unit 4', 4), ('target_unsupported', 'sqlp_ep unit 5', 5),
  ('target_unidentified', 'sqlp_ep unit 6', 6), ('target_never_read', 'sqlp_ep unit 7', 7))
  v (k, s, u);

SELECT pg_temp.is(
  (
    SELECT detail FROM health.problems
    WHERE subject = 'sqlp_ep unit 5'
  ),
  format(
    'probed at %s: elite_440 product code ELITE440-443 (not accepted), serial SIM-4430; '
    || 'at 10.0.0.1:502 unit 5 via sqlp_a, no profile', now() - interval '1 hour'
  ),
  'an unsupported target''s detail gives the product code and serial read'
);

SELECT pg_temp.is(
  (
    SELECT detail FROM health.problems
    WHERE subject = 'sqlp_ep unit 8'
  ),
  'no probe since it came into service; at 10.0.0.1:502 unit 8 via sqlp_a, no profile',
  'a target never probed says so'
);

SELECT pg_temp.is(
  registry.collector_config('sqlp_a') #> '{endpoints,0,probe}',
  '[4, 5, 6, 7, 8, 9, 10]'::jsonb,
  'the config serves the endpoint''s targets with no profile as its probe'
);

SELECT pg_temp.is(
  (SELECT jsonb_agg(m -> 'unit_id') FROM jsonb_array_elements(
    registry.collector_config('sqlp_a') #> '{endpoints,0,meters}'
  ) m),
  '[1]'::jsonb,
  'and only its profiled targets as its meters'
);

-- Setting a profile from a probe.
SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '22023', 'refused: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.profile_target_from_probe('sqlp_ep', 1)$q$,
  $q$SELECT admin.profile_target_from_probe('sqlp_ep', 5)$q$,
  $q$SELECT admin.profile_target_from_probe('sqlp_ep', 7)$q$,
  $q$SELECT admin.profile_target_from_probe('sqlp_ep', 8)$q$,
  $q$SELECT admin.profile_target_from_probe('sqlp_ep', 11)$q$
]) q;

SELECT admin.profile_target_from_probe('sqlp_ep', 4);

SELECT pg_temp.is(
  (
    SELECT format('%s %s %s', profile, valid_from = now() - interval '1 hour', in_service)
    FROM registry.target_history
    WHERE (endpoint_id, unit_id) = ('sqlp_ep', 4) AND period @> now()
  ),
  'elite_440 t t',
  'a target identified by its probe gets the profile that accepts its code, from the probe''s '
  || 'time'
);

SELECT pg_temp.is(
  (SELECT jsonb_agg(m -> 'unit_id') FROM jsonb_array_elements(
    registry.collector_config('sqlp_a') #> '{endpoints,0,meters}'
  ) m),
  '[1, 4]'::jsonb,
  'and is served as a meter, no longer probed'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(kind, ', ') FROM health.problems
    WHERE subject = 'sqlp_ep unit 4'
  ),
  'target_never_read',
  'and its target_identified clears: it is expected to give readings now, and has none yet'
);

-- An endpoint whose units are all probed is never silent for want of readings.
SELECT admin.register_endpoint(
  endpoint_id => 'sqlp_ep2', valid_from => now() - interval '3 days', collector_id => 'sqlp_a',
  host => '10.0.0.2', port => 502, framing => 'tcp', polled_by_other_system => false,
  timeout_ms => 5000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
  reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000, interval_ms => 900000,
  retry_ms => 1800000, copy => false
);
SELECT admin.register_target(
  endpoint_id => 'sqlp_ep2', unit_id => 3,
  valid_from => now() - interval '3 days', profile => null, interval_ms => null, retry_ms => null
);

SELECT pg_temp.is(
  (
    SELECT string_agg(kind, ', ' ORDER BY kind) FROM health.problems
    WHERE endpoint_id = 'sqlp_ep2'
  ),
  'target_never_read',
  'an endpoint with only probed units raises its units'' problems, not endpoint_never_read'
);

SELECT pg_temp.is(
  (
    SELECT jsonb_build_object('meters', e -> 'meters', 'probe', e -> 'probe')
    FROM jsonb_array_elements(registry.collector_config('sqlp_a') -> 'endpoints') e
    WHERE e ->> 'host' = '10.0.0.2'
  ),
  '{"meters": [], "probe": [3]}'::jsonb,
  'and is served with no meters and its probe'
);

ROLLBACK;
