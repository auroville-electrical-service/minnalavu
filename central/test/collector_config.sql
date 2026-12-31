-- The polling config served from the registry: api.collector_config gives
-- the calling collector its endpoints and targets in service now, as
-- contract/fixtures/config.v1.basic.json for a registry holding that
-- config; every ingest answer carries its digest, as
-- contract/fixtures/config.v1.digests.json computes it; and a collector's
-- report of a refused config is kept and raised as config_refused.

\ir lib/assert.sql
\ir lib/reported.sql
\ir lib/problems.sql
\set basic `cat ../contract/fixtures/config.v1.basic.json`
\set digests `cat ../contract/fixtures/config.v1.digests.json`
\set batch `cat ../contract/fixtures/batch.v1.basic.json`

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

SELECT admin.create_collector(c)
FROM unnest(ARRAY['sqltest_srv_a', 'sqltest_srv_b', 'sqltest_srv_c']) c;

-- Call api.collector_config as role, as PostgREST does after SET ROLE.
CREATE FUNCTION pg_temp.config_as(role text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  config jsonb;
BEGIN
  EXECUTE format('SET LOCAL ROLE %I', role);
  config := api.collector_config();
  RESET ROLE;
  RETURN config;
END
$$;

-- A heartbeat from contract/fixtures/batch.v1.basic.json, with id and the
-- backlog's config (none when NULL).
CREATE FUNCTION pg_temp.heartbeat(batch jsonb, id uuid, config jsonb) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT CASE WHEN config IS NULL THEN b ELSE jsonb_set(b, '{backlog,config}', config) END
  FROM (SELECT batch || jsonb_build_object('batch_id', id, 'readings', '[]'::jsonb,
                                           'missed_reads', '[]'::jsonb) AS b) x
$$;

-- An endpoint of a config, registered as id from valid_from.
CREATE FUNCTION pg_temp.endpoint(id text, collector text, e jsonb, valid_from timestamptz)
RETURNS bigint
LANGUAGE sql AS $$
  SELECT admin.register_endpoint(
    endpoint_id => id, valid_from => valid_from, collector_id => collector,
    host => e ->> 'host', port => (e ->> 'port')::integer,
    framing => (e ->> 'framing')::registry.framing,
    polled_by_other_system => (e ->> 'polled_by_other_system')::boolean,
    timeout_ms => (e ->> 'timeout_ms')::integer, max_timeouts => (e ->> 'max_timeouts')::integer,
    retries => (e ->> 'retries')::integer, busy_backoff_ms => (e ->> 'busy_backoff_ms')::integer,
    reconnect_backoff_min_ms => (e #>> '{reconnect_backoff_ms,min}')::integer,
    reconnect_backoff_max_ms => (e #>> '{reconnect_backoff_ms,max}')::integer,
    interval_ms => (e ->> 'interval_ms')::integer, retry_ms => (e ->> 'retry_ms')::integer,
    copy => (e ->> 'copy')::boolean)
$$;

-- The config's copy window, two days ago, and another from tomorrow.
SELECT admin.set_copy_window(
  collector_id => 'sqltest_srv_a', valid_from => now() - interval '2 days',
  start_time => (:'basic'::jsonb #>> '{copy_window,start}')::time,
  end_time => (:'basic'::jsonb #>> '{copy_window,end}')::time
);
SELECT admin.set_copy_window(
  collector_id => 'sqltest_srv_a', valid_from => now() + interval '1 day',
  start_time => '04:00', end_time => '05:00'
);
SELECT admin.set_copy_window(
  collector_id => 'sqltest_srv_b', valid_from => now() - interval '2 days',
  start_time => '23:30', end_time => '00:05'
);

-- Each of a config's endpoints as sqltest_srv_<i>, with its meters as
-- targets and their serials as meters placed there, two days ago.
SELECT pg_temp.endpoint('sqltest_srv_' || i, 'sqltest_srv_a', e, now() - interval '2 days')
FROM jsonb_array_elements(:'basic'::jsonb -> 'endpoints') WITH ORDINALITY x (e, i);

SELECT
  admin.register_target(
    endpoint_id => 'sqltest_srv_' || i, unit_id => (m ->> 'unit_id')::integer,
    valid_from => now() - interval '2 days', profile => m ->> 'profile',
    interval_ms => (m ->> 'interval_ms')::integer,
    retry_ms => (m ->> 'retry_ms')::integer
  )
FROM jsonb_array_elements(:'basic'::jsonb -> 'endpoints') WITH ORDINALITY x (e, i)
CROSS JOIN jsonb_array_elements(e -> 'meters') m;

SELECT pg_temp.reported(m ->> 'serial')
FROM jsonb_array_elements(:'basic'::jsonb -> 'endpoints') e
CROSS JOIN jsonb_array_elements(e -> 'meters') m
WHERE m ? 'serial';

SELECT
  admin.register_meter(
    serial => m ->> 'serial', valid_from => now() - interval '2 days',
    endpoint_id => 'sqltest_srv_' || i, unit_id => (m ->> 'unit_id')::integer
  )
FROM jsonb_array_elements(:'basic'::jsonb -> 'endpoints') WITH ORDINALITY x (e, i)
CROSS JOIN jsonb_array_elements(e -> 'meters') m
WHERE m ? 'serial';

-- What is not in service now: a target retired, a target from tomorrow, a
-- meter retired from a target that is still polled, an endpoint retired and
-- one from tomorrow; and an endpoint of another collector.
SELECT admin.register_target(
  endpoint_id => 'sqltest_srv_1', unit_id => 5,
  valid_from => now() - interval '2 days',
  profile => 'elite_440',
  interval_ms => NULL,
  retry_ms => NULL
);
SELECT admin.retire_target(
  endpoint_id => 'sqltest_srv_1', unit_id => 5,
  valid_from => now() - interval '1 day'
);
SELECT admin.register_target(
  endpoint_id => 'sqltest_srv_1', unit_id => 6,
  valid_from => now() + interval '1 day',
  profile => 'elite_440',
  interval_ms => NULL,
  retry_ms => NULL
);
SELECT pg_temp.reported('SQLSRV-GONE');
SELECT admin.register_meter(
  serial => 'SQLSRV-GONE', valid_from => now() - interval '2 days',
  endpoint_id => 'sqltest_srv_1', unit_id => 3
);
SELECT admin.retire_meter(serial => 'SQLSRV-GONE', valid_from => now() - interval '1 day');

SELECT pg_temp.endpoint(
  'sqltest_srv_old', 'sqltest_srv_a',
  jsonb_set(:'basic'::jsonb #> '{endpoints,0}', '{host}', '"192.0.2.99"'),
  now() - interval '2 days'
);
SELECT admin.register_target(
  endpoint_id => 'sqltest_srv_old', unit_id => 1,
  valid_from => now() - interval '2 days',
  profile => 'elite_440',
  interval_ms => NULL,
  retry_ms => NULL
);
SELECT admin.retire_target(
  endpoint_id => 'sqltest_srv_old', unit_id => 1,
  valid_from => now() - interval '1 day'
);
SELECT
  admin.retire_endpoint(endpoint_id => 'sqltest_srv_old', valid_from => now() - interval '1 day');

SELECT pg_temp.endpoint(
  'sqltest_srv_new', 'sqltest_srv_a',
  jsonb_set(:'basic'::jsonb #> '{endpoints,0}', '{host}', '"192.0.2.98"'),
  now() + interval '1 day'
);
SELECT admin.register_target(
  endpoint_id => 'sqltest_srv_new', unit_id => 1,
  valid_from => now() + interval '1 day',
  profile => 'elite_440',
  interval_ms => NULL,
  retry_ms => NULL
);

SELECT pg_temp.endpoint(
  'sqltest_srv_b1', 'sqltest_srv_b',
  jsonb_set(:'basic'::jsonb #> '{endpoints,0}', '{host}', '"192.0.2.77"'),
  now() - interval '2 days'
);
SELECT admin.register_target(
  endpoint_id => 'sqltest_srv_b1', unit_id => 9,
  valid_from => now() - interval '2 days',
  profile => 'elite_500',
  interval_ms => NULL,
  retry_ms => NULL
);

-- Serving

SELECT pg_temp.is(
  pg_temp.config_as('collector_sqltest_srv_a'), :'basic'::jsonb,
  'a collector is served the config the registry holds for it now: its copy window in force, '
  || 'its endpoints and targets in service, whether each copies, the serial placed at each, '
  || 'an interval and a retry only where a target has its own, and an endpoint another system polls as it is'
);

SELECT pg_temp.is(
  pg_temp.config_as('collector_sqltest_srv_b') -> 'copy_window',
  '{"start": "23:30", "end": "00:05"}'::jsonb,
  'a copy window is served in hours and minutes, one across midnight as it is'
);

SELECT pg_temp.is(
  pg_temp.config_as('collector_sqltest_srv_b') #>> '{endpoints,0,host}'
  || ' ' || jsonb_array_length(pg_temp.config_as('collector_sqltest_srv_b') -> 'endpoints'),
  '192.0.2.77 1',
  'another collector is served its own endpoints and only those'
);

SELECT
  pg_temp.endpoint(
    'sqltest_srv_b' || i, 'sqltest_srv_b',
    :'basic'::jsonb #> '{endpoints,0}' || jsonb_build_object('host', host, 'port', port),
    now() - interval '1 day'
  )
FROM (
  VALUES (2, 'ab.example.invalid', 502), (3, '192.0.2.77', 501),
  (4, 'a-z.example.invalid', 502)
) v (i, host, port);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s:%s', e ->> 'host', e ->> 'port'), ' ' ORDER BY i)
    FROM
      jsonb_array_elements(pg_temp.config_as('collector_sqltest_srv_b') -> 'endpoints')
      WITH ORDINALITY x (e, i)
  ),
  '192.0.2.77:501 192.0.2.77:502 a-z.example.invalid:502 ab.example.invalid:502',
  'endpoints are served by host, by its bytes whatever the collation, then by port'
);

SELECT pg_temp.is(
  pg_temp.config_as('collector_sqltest_srv_c'),
  '{"schema_version": 1, "endpoints": []}'::jsonb,
  'a collector with no endpoint in service and no copy window is served a config with neither, '
  || 'for it to refuse'
);

SELECT pg_temp.endpoint(
  'sqltest_srv_c1', 'sqltest_srv_c', :'basic'::jsonb #> '{endpoints,1}',
  now() - interval '1 day'
);
SELECT pg_temp.is(
  pg_temp.config_as('collector_sqltest_srv_c') #> '{endpoints,0,meters}',
  '[]'::jsonb,
  'an endpoint with no target in service is served with no meters, for the collector to refuse'
);

SELECT pg_temp.is(
  pg_temp.sqlstate_as('collector', 'SELECT api.collector_config()'), 'PT403',
  'a role that is not a registered collector is refused'
);

-- The digest

SELECT
  pg_temp.is(
    registry.canonical_json(pg_temp.applied(:'basic', c -> 'changes')),
    c ->> 'canonical', 'the canonical encoding of the contract''s case ' || (c ->> 'name')
  )
FROM jsonb_array_elements(:'digests'::jsonb -> 'cases') c;

SELECT
  pg_temp.is(
    registry.config_digest(pg_temp.applied(:'basic', c -> 'changes')),
    c ->> 'digest', 'the digest of the contract''s case ' || (c ->> 'name')
  )
FROM jsonb_array_elements(:'digests'::jsonb -> 'cases') c;

CREATE TEMP TABLE answers (name text PRIMARY KEY, answer jsonb);
INSERT INTO answers VALUES ('a', pg_temp.ingest_as(
  'collector_sqltest_srv_a',
  pg_temp.heartbeat(:'batch', 'd0000000-0000-4000-8000-000000000001', NULL)
));

SELECT pg_temp.is(
  (
    SELECT answer ->> 'config_digest' FROM answers
    WHERE name = 'a'
  ),
  (
    SELECT c ->> 'digest' FROM jsonb_array_elements(:'digests'::jsonb -> 'cases') c
    WHERE c ->> 'name' = 'the basic config'
  ),
  'a heartbeat''s answer carries the digest of the config the collector is served'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_srv_b',
    pg_temp.heartbeat(:'batch', 'd0000000-0000-4000-8000-000000000002', NULL)
  ) ->> 'config_digest',
  registry.config_digest(pg_temp.config_as('collector_sqltest_srv_b')),
  'each collector''s answer carries the digest of its own config'
);

SELECT admin.change_target(
  endpoint_id => 'sqltest_srv_1', unit_id => 1, valid_from => now(),
  profile => 'elite_440', interval_ms => 120000, retry_ms => NULL
);

SELECT pg_temp.ok(
  pg_temp.ingest_as(
    'collector_sqltest_srv_a',
    pg_temp.heartbeat(:'batch', 'd0000000-0000-4000-8000-000000000003', NULL)
  ) ->> 'config_digest'
  IS DISTINCT FROM (
    SELECT answer ->> 'config_digest' FROM answers
    WHERE name = 'a'
  ),
  'a change in the registry changes the digest in the next answer'
);

-- The backlog's config, and config_refused

\set applied '"2c388b5c1378b6a36c1f728314a7fbe63c02fb5a86a3ce3cf6ccbf9cfacbdbf7"'
\set refused '"2cf772dc2fe3fa41bcb78fc199dbecc33367d586949aff93180095504be3205d"'

SELECT pg_temp.ingest_as(
  'collector_sqltest_srv_a',
  pg_temp.heartbeat(
    :'batch', 'd0000000-0000-4000-8000-000000000004',
    jsonb_build_object(
      'digest', :'applied'::jsonb, 'refused_digest', :'refused'::jsonb,
      'reason', E'endpoints: must have\nat least 1 item'
    )
  )
);

SELECT pg_temp.is(
  (
    SELECT format('%s %s %s', config_digest, config_refused_digest, config_refusal_reason)
    FROM store.uploads
    WHERE batch_id = 'd0000000-0000-4000-8000-000000000004'
  ),
  format(
    '%s %s %s', :'applied'::jsonb #>> '{}', :'refused'::jsonb #>> '{}',
    E'endpoints: must have\nat least 1 item'
  ),
  'the upload keeps the backlog''s config as the collector reported it'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s: %s', kind, subject, detail), '; ')
    FROM health.problems
    WHERE kind = 'config_refused'
  ),
  format(
    'config_refused sqltest_srv_a: refused the served config %s '
    || '(endpoints: must have?at least 1 item); still applying %s',
    :'refused'::jsonb #>> '{}', :'applied'::jsonb #>> '{}'
  ),
  'a collector whose latest upload reports a refused config raises config_refused, '
  || 'with the digests and the reason, control characters shown as ?'
);
SELECT pg_temp.is(
  pg_temp.keys('config_refused', 'sqltest_srv_a'), 'sqltest_srv_a/-/-:-/-/-',
  'a refused config''s problem names only its collector'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_srv_c',
  pg_temp.heartbeat(
    :'batch', 'd0000000-0000-4000-8000-000000000005',
    jsonb_build_object(
      'digest', :'applied'::jsonb, 'refused_digest', :'refused'::jsonb,
      'reason', 'endpoints[0].meters: must have at least 1 item'
    )
  )
);
SELECT admin.retire_endpoint(endpoint_id => 'sqltest_srv_c1', valid_from => now());

SELECT pg_temp.is(
  (
    SELECT string_agg(subject, ', ') FROM health.problems
    WHERE kind = 'config_refused'
  ),
  'sqltest_srv_a',
  'a collector with no endpoint in service raises no config_refused'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_srv_a',
  pg_temp.heartbeat(
    :'batch', 'd0000000-0000-4000-8000-000000000006',
    jsonb_build_object('digest', :'applied'::jsonb, 'refused_digest', NULL, 'reason', NULL)
  )
);

SELECT pg_temp.is(
  (
    SELECT count(*) FROM health.problems
    WHERE kind = 'config_refused'
  ), 0::bigint,
  'config_refused clears when the latest upload reports no refused config'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_srv_a',
  pg_temp.heartbeat(
    :'batch', 'd0000000-0000-4000-8000-000000000008',
    jsonb_build_object(
      'digest', :'applied'::jsonb, 'refused_digest', :'refused'::jsonb,
      'reason', 'x'
    )
  )
);
SELECT pg_temp.ingest_as(
  'collector_sqltest_srv_a',
  pg_temp.heartbeat(:'batch', 'd0000000-0000-4000-8000-000000000007', NULL)
);

SELECT pg_temp.is(
  (
    SELECT count(*) FROM health.problems
    WHERE kind = 'config_refused'
  ), 0::bigint,
  'nor is it raised when the latest upload reports no config at all'
);

-- trailing_crc

-- An endpoint of a config changed from valid_from, with trailing_crc.
CREATE FUNCTION pg_temp.change(id text, e jsonb, valid_from timestamptz, trailing_crc boolean)
RETURNS bigint
LANGUAGE sql AS $$
  SELECT admin.change_endpoint(
    endpoint_id => id, valid_from => valid_from, collector_id => 'sqltest_srv_a',
    host => e ->> 'host', port => (e ->> 'port')::integer,
    framing => (e ->> 'framing')::registry.framing,
    polled_by_other_system => (e ->> 'polled_by_other_system')::boolean,
    timeout_ms => (e ->> 'timeout_ms')::integer, max_timeouts => (e ->> 'max_timeouts')::integer,
    retries => (e ->> 'retries')::integer, busy_backoff_ms => (e ->> 'busy_backoff_ms')::integer,
    reconnect_backoff_min_ms => (e #>> '{reconnect_backoff_ms,min}')::integer,
    reconnect_backoff_max_ms => (e #>> '{reconnect_backoff_ms,max}')::integer,
    interval_ms => (e ->> 'interval_ms')::integer, retry_ms => (e ->> 'retry_ms')::integer,
    copy => (e ->> 'copy')::boolean, trailing_crc => trailing_crc, adjust_clocks => false)
$$;

SELECT pg_temp.is(
  (
    SELECT count(*) FROM health.problems
    WHERE kind = 'endpoint_trailing_crc'
  ), 0::bigint,
  'no endpoint_trailing_crc until an endpoint is marked trailing_crc'
);

SELECT pg_temp.change(
  'sqltest_srv_1', :'basic'::jsonb #> '{endpoints,0}',
  now() - interval '1 hour', TRUE
);
SELECT pg_temp.change(
  'sqltest_srv_1', :'basic'::jsonb #> '{endpoints,0}',
  now() - interval '30 minutes', TRUE
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', e ->> 'host', coalesce(e -> 'trailing_crc', 'null')), ', ')
    FROM jsonb_array_elements(pg_temp.config_as('collector_sqltest_srv_a') -> 'endpoints') e
  ),
  '192.0.2.10 true, gateway-b.example.invalid null',
  'an endpoint marked trailing_crc is served with it, and one not marked without it'
);

SELECT pg_temp.is(
  (
    SELECT format('%s %s %s %s', subject, endpoint_id, coalesce(unit_id::text, '-'), detail)
    FROM health.problems
    WHERE kind = 'endpoint_trailing_crc'
  ),
  format(
    'sqltest_srv_1 sqltest_srv_1 - appends the reply''s RTU CRC inside the Modbus TCP frame, '
    || 'marked so since %s; the collector takes such replies without it, and has not '
    || 'counted them since; at 192.0.2.10:502 via sqltest_srv_a', now() - interval '1 hour'
  ),
  'a marked endpoint is an endpoint_trailing_crc problem, keyed on the endpoint alone, '
  || 'since its run of trailing_crc began'
);

-- Its CRC trims, from latency days at its address since the mark: dated
-- relative to now(). `day` is the mark's UTC date.
CREATE FUNCTION pg_temp.trims(
  day date, unit integer, started text, trimmed bigint,
  answered boolean
)
RETURNS void
LANGUAGE sql AS $$
  INSERT INTO store.latency_days
    (collector_id, endpoint_host, endpoint_port, unit_id, day, poller_started_at,
     buckets_version, retries, timeouts, max_ms, buckets, batch_id, crc_trimmed)
  SELECT 'sqltest_srv_a', '192.0.2.10', 502, unit, day, started::timestamptz, 1, 0,
         CASE WHEN answered THEN 0 ELSE 5 END, CASE WHEN answered THEN 61000 END,
         array_fill(0::bigint, ARRAY[43]) || CASE WHEN answered THEN 1::bigint ELSE 0 END,
         batch_id, trimmed
  FROM store.batches WHERE collector_id = 'sqltest_srv_a' LIMIT 1
$$;

CREATE TEMP TABLE mark AS
SELECT ((now() - interval '1 hour') AT TIME ZONE 'UTC')::date AS day;

-- A trim before the mark, a day nothing answered, and an entry that did not
-- count them: none of them a count since the mark.
SELECT pg_temp.trims(day - 1, 1, '2020-01-01T00:00:00Z', 50, TRUE) FROM mark;
SELECT pg_temp.trims(day, 1, '2020-01-01T00:00:00Z', 0, FALSE) FROM mark;
SELECT pg_temp.trims(day, 1, '2020-01-02T00:00:00Z', NULL, TRUE) FROM mark;

SELECT pg_temp.is(
  (
    SELECT detail FROM health.problems
    WHERE kind = 'endpoint_trailing_crc'
  ) ~ 'has not counted',
  TRUE,
  'trims before the mark, on a day nothing answered, or not counted, are no count since the mark'
);

SELECT pg_temp.trims(day, 2, '2020-01-03T00:00:00Z', 0, TRUE) FROM mark;

SELECT pg_temp.is(
  (
    SELECT substring(detail FROM 'without it(.*); at ') FROM health.problems
    WHERE kind = 'endpoint_trailing_crc'
  ),
  format(
    ', and took none on any day its units answered since %s: its replies may be plain now',
    (SELECT day FROM mark)
  ),
  'a marked endpoint whose units answered with nothing trimmed since the mark may no longer '
  || 'need it'
);

SELECT pg_temp.trims(day, 3, '2020-01-04T00:00:00Z', 4, TRUE) FROM mark;
SELECT pg_temp.trims(day, 4, '2020-01-04T00:00:00Z', 7, TRUE) FROM mark;

SELECT pg_temp.is(
  (
    SELECT substring(detail FROM 'without it(.*); at ') FROM health.problems
    WHERE kind = 'endpoint_trailing_crc'
  ),
  format(', 11 on %s, the last day it took one', (SELECT day FROM mark)),
  'otherwise the last day the collector took a reply without its CRC there, and how many'
);

SELECT pg_temp.is(
  pg_temp.sqlstate_as('postgres', format(
    'SELECT pg_temp.change(%L, %L, now(), true)', 'sqltest_srv_2',
    :'basic'::jsonb #> '{endpoints,1}'
  )),
  '23514',
  'an RTU over TCP endpoint cannot be marked trailing_crc'
);

-- adjust_clocks

CREATE FUNCTION pg_temp.adjusted(id text, adjust boolean, other boolean) RETURNS bigint
LANGUAGE sql AS $$
  SELECT admin.change_endpoint(
    endpoint_id => id, valid_from => now(), collector_id => h.collector_id, host => h.host,
    port => h.port, framing => h.framing, polled_by_other_system => other,
    timeout_ms => h.timeout_ms, max_timeouts => h.max_timeouts, retries => h.retries,
    busy_backoff_ms => h.busy_backoff_ms,
    reconnect_backoff_min_ms => h.reconnect_backoff_min_ms,
    reconnect_backoff_max_ms => h.reconnect_backoff_max_ms, interval_ms => h.interval_ms,
    retry_ms => h.retry_ms, copy => h.copy, trailing_crc => false, adjust_clocks => adjust)
  FROM registry.endpoint_history h WHERE h.endpoint_id = id AND h.period @> now()
$$;

-- Each endpoint served, with its adjust_clocks.
CREATE FUNCTION pg_temp.served_adjust() RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('%s %s', e ->> 'host', coalesce(e -> 'adjust_clocks', 'null')), ', ')
  FROM jsonb_array_elements(pg_temp.config_as('collector_sqltest_srv_a') -> 'endpoints') e
$$;

SELECT pg_temp.is(
  pg_temp.served_adjust(), '192.0.2.10 null, gateway-b.example.invalid null',
  'an endpoint registered without adjust_clocks is served without it'
);

SELECT pg_temp.adjusted('sqltest_srv_1', TRUE, FALSE);

SELECT pg_temp.is(
  pg_temp.served_adjust(), '192.0.2.10 true, gateway-b.example.invalid null',
  'one switched on is served with it'
);

SELECT pg_temp.adjusted('sqltest_srv_1', FALSE, FALSE);

SELECT pg_temp.is(
  pg_temp.served_adjust(), '192.0.2.10 null, gateway-b.example.invalid null',
  'and switched off again, without it'
);

SELECT pg_temp.is(
  pg_temp.sqlstate_as('postgres', $q$SELECT pg_temp.adjusted('sqltest_srv_2', true, true)$q$),
  '23514',
  'an endpoint another system polls cannot be switched on'
);

ROLLBACK;
