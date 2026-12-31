-- The device registry: changes add effective-dated rows and never lose
-- history; the history stays consistent, back-dated changes included.

\ir lib/assert.sql
\ir lib/reported.sql

BEGIN;

SELECT admin.create_collector('sqltest_reg_a');
SELECT admin.create_collector('sqltest_reg_b');

-- An endpoint with the polling settings of the collector's example config.
CREATE FUNCTION pg_temp.endpoint(id text, valid_from timestamptz, collector text, host text)
RETURNS bigint
LANGUAGE sql AS $$
  SELECT admin.register_endpoint(
    endpoint_id => id, valid_from => valid_from, collector_id => collector, host => host,
    port => 502, framing => 'tcp', polled_by_other_system => false, timeout_ms => 1000,
    max_timeouts => 3, retries => 2, busy_backoff_ms => 500, reconnect_backoff_min_ms => 1000,
    reconnect_backoff_max_ms => 60000, interval_ms => 900000, retry_ms => 1800000)
$$;

-- A target from valid_from, polled as an elite_440 at its endpoint's interval.
CREATE FUNCTION pg_temp.target(endpoint text, unit integer, valid_from timestamptz) RETURNS bigint
LANGUAGE sql AS $$
  SELECT admin.register_target(endpoint_id => endpoint, unit_id => unit, valid_from => valid_from,
    profile => 'elite_440', interval_ms => NULL, retry_ms => NULL)
$$;

-- A meter's history, one period per line.
CREATE FUNCTION pg_temp.meter_history(s text) RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('[%s, %s) %s %s/%s', valid_from::date,
                           coalesce(valid_to::date::text, 'open'),
                           CASE WHEN in_service THEN 'in' ELSE 'retired' END, endpoint_id,
                           unit_id),
                    E'\n' ORDER BY valid_from)
  FROM registry.meter_history WHERE serial = s
$$;

-- A target's history, one period per line.
CREATE FUNCTION pg_temp.target_history(endpoint text, unit integer) RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('[%s, %s) %s %s %s', valid_from::date,
                           coalesce(valid_to::date::text, 'open'),
                           CASE WHEN in_service THEN 'in' ELSE 'retired' END, profile,
                           coalesce(interval_ms::text, 'endpoint')),
                    E'\n' ORDER BY valid_from)
  FROM registry.target_history WHERE endpoint_id = endpoint AND unit_id = unit
$$;

SELECT pg_temp.endpoint('sqltest_ep_1', '2026-01-01Z', 'sqltest_reg_a', '10.0.0.21');
SELECT pg_temp.endpoint('sqltest_ep_2', '2026-01-01Z', 'sqltest_reg_a', '10.0.0.22');
SELECT pg_temp.target(e, u, '2026-01-01Z')
FROM (
  VALUES ('sqltest_ep_1', 1), ('sqltest_ep_1', 2), ('sqltest_ep_2', 5),
  ('sqltest_ep_2', 6)
) v (e, u);

SELECT admin.change_target(
  endpoint_id => 'sqltest_ep_1', unit_id => 1,
  valid_from => '2026-02-01Z', profile => 'elite_440', interval_ms => 60000, retry_ms => NULL
);
SELECT admin.change_target(
  endpoint_id => 'sqltest_ep_1', unit_id => 1,
  valid_from => '2026-01-15Z', profile => 'elite_440', interval_ms => 300000, retry_ms => NULL
);

SELECT pg_temp.is(
  pg_temp.target_history('sqltest_ep_1', 1),
  '[2026-01-01, 2026-01-15) in elite_440 endpoint' || E'\n'
  || '[2026-01-15, 2026-02-01) in elite_440 300000' || E'\n'
  || '[2026-02-01, open) in elite_440 60000',
  'a target''s interval changes each add a period, and a back-dated one holds only until the '
  || 'change after it'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '23503', 'refused, never read: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.register_meter(serial => 'SQLREG-0001', valid_from => '2026-01-01Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 1)$q$
]) q;

SELECT pg_temp.reported(s)
FROM unnest(ARRAY['SQLREG-0001', 'SQLREG-0002', 'SQLREG-0009', 'SQLREG-0010']) s;

SELECT admin.register_meter(
  serial => 'SQLREG-0001', valid_from => '2026-01-01Z',
  endpoint_id => 'sqltest_ep_1', unit_id => 1
);
SELECT admin.change_meter(
  serial => 'SQLREG-0001', valid_from => '2026-03-01Z',
  endpoint_id => 'sqltest_ep_2', unit_id => 5
);
SELECT admin.retire_meter(serial => 'SQLREG-0001', valid_from => '2026-04-01Z');

SELECT pg_temp.is(
  pg_temp.meter_history('SQLREG-0001'),
  '[2026-01-01, 2026-03-01) in sqltest_ep_1/1' || E'\n'
  || '[2026-03-01, 2026-04-01) in sqltest_ep_2/5' || E'\n'
  || '[2026-04-01, open) retired sqltest_ep_2/5',
  'a move and a retirement each add a period; the earlier ones stay'
);

SELECT pg_temp.is(
  (
    SELECT count(*) FROM registry.meter_versions
    WHERE serial = 'SQLREG-0001'
  ),
  3::bigint,
  'each change is a row of its own, and a target''s changes add none to its meter'
);

SELECT admin.change_meter(
  serial => 'SQLREG-0001', valid_from => '2026-03-01Z',
  endpoint_id => 'sqltest_ep_2', unit_id => 6
);

SELECT pg_temp.is(
  (
    SELECT format('%s %s', unit_id, valid_to) FROM registry.meter_history
    WHERE serial = 'SQLREG-0001' AND valid_from = '2026-03-01Z'
  ),
  '6 2026-04-01 00:00:00+00',
  'a correction at the same valid_from holds in place of the mistaken row'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(unit_id::text, ' ' ORDER BY version_id) FROM registry.meter_versions
    WHERE serial = 'SQLREG-0001' AND valid_from = '2026-03-01Z'
  ),
  '5 6',
  'the mistaken row is kept beside its correction'
);

SELECT
  admin.retire_target(endpoint_id => 'sqltest_ep_2', unit_id => 6, valid_from => '2026-05-01Z');

SELECT pg_temp.is(
  pg_temp.target_history('sqltest_ep_2', 6),
  '[2026-01-01, 2026-05-01) in elite_440 endpoint' || E'\n'
  || '[2026-05-01, open) retired elite_440 endpoint',
  'a retired target keeps how it was last polled'
);

SELECT admin.change_endpoint(
  endpoint_id => 'sqltest_ep_2', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_b',
  host => '10.1.0.5', port => 502, framing => 'rtu_over_tcp', polled_by_other_system => FALSE,
  timeout_ms => 1000, max_timeouts => NULL, retries => 2, busy_backoff_ms => 500,
  reconnect_backoff_min_ms => 1000,
  reconnect_backoff_max_ms => 60000,
  interval_ms => 900000,
  retry_ms => 1800000,
  copy => FALSE,
  trailing_crc => FALSE, adjust_clocks => false
);

SELECT pg_temp.is(
  (SELECT
    string_agg(
      format('%s %s %s:%s %s', valid_from::date, collector_id, host, port, framing),
      ', ' ORDER BY valid_from
    )
  FROM registry.endpoint_history
  WHERE endpoint_id = 'sqltest_ep_2'),
  '2026-01-01 sqltest_reg_a 10.0.0.22:502 tcp, 2026-05-01 sqltest_reg_b 10.1.0.5:502 rtu_over_tcp',
  'an endpoint keeps its identity and history across a move to another collector'
);

-- Copying: off for a new endpoint unless switched on, and stated by every change.
SELECT pg_temp.endpoint('sqltest_ep_copy', '2026-01-01Z', 'sqltest_reg_a', '10.0.0.29');
SELECT admin.change_endpoint(
  endpoint_id => 'sqltest_ep_copy', valid_from => '2026-03-01Z', collector_id => 'sqltest_reg_a',
  host => '10.0.0.29', port => 502, framing => 'tcp', polled_by_other_system => FALSE,
  timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
  reconnect_backoff_min_ms => 1000,
  reconnect_backoff_max_ms => 60000,
  interval_ms => 900000,
  retry_ms => 1800000,
  copy => TRUE, trailing_crc => FALSE, adjust_clocks => false
);
SELECT admin.retire_endpoint(endpoint_id => 'sqltest_ep_copy', valid_from => '2026-04-01Z');

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '%s %s %s', valid_from::date,
      CASE WHEN in_service THEN 'in' ELSE 'retired' END,
      CASE WHEN copy THEN 'copies' ELSE 'copies nothing' END
    ),
    ', ' ORDER BY valid_from)
  FROM registry.endpoint_history
  WHERE endpoint_id = 'sqltest_ep_copy'),
  '2026-01-01 in copies nothing, 2026-03-01 in copies, 2026-04-01 retired copies',
  'an endpoint registered without copy copies nothing; a change switches copying on from '
  || 'its valid_from; a retired endpoint keeps whether it copied'
);

SELECT pg_temp.is(
  pg_temp.sqlstate_as('postgres', $q$SELECT admin.change_endpoint(
    endpoint_id => 'sqltest_ep_copy', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_a',
    host => '10.0.0.29', port => 502, framing => 'tcp', polled_by_other_system => false,
    timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
    reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000,
    interval_ms => 900000, retry_ms => 1800000)$q$),
  '42883',
  'a change that leaves copy out is refused, so it cannot switch copying off unseen'
);

SELECT pg_temp.is(
  pg_temp.sqlstate_as('postgres', $q$SELECT admin.change_endpoint(
    endpoint_id => 'sqltest_ep_copy', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_a',
    host => '10.0.0.29', port => 502, framing => 'tcp', polled_by_other_system => false,
    timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
    reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000,
    interval_ms => 900000, retry_ms => 1800000, copy => NULL, trailing_crc => false, adjust_clocks => false)$q$),
  '23502',
  'a change with copy NULL is refused'
);

SELECT admin.register_meter(
  serial => 'SQLREG-0002', valid_from => '2026-01-01Z',
  endpoint_id => 'sqltest_ep_1', unit_id => 2
);
SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '23503', 'refused, never read: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.swap_meter(old_serial => 'SQLREG-0002', new_serial => 'SQLREG-0003',
       swapped_at => '2026-06-01Z')$q$
]) q;

SELECT pg_temp.reported('SQLREG-0003');
SELECT admin.swap_meter(
  old_serial => 'SQLREG-0002', new_serial => 'SQLREG-0003',
  swapped_at => '2026-06-01Z'
);
SELECT admin.change_target(
  endpoint_id => 'sqltest_ep_1', unit_id => 2,
  valid_from => '2026-06-01Z', profile => 'elite_500', interval_ms => NULL, retry_ms => NULL
);

SELECT pg_temp.is(
  pg_temp.meter_history('SQLREG-0002') || E'\n' || pg_temp.meter_history('SQLREG-0003'),
  '[2026-01-01, 2026-06-01) in sqltest_ep_1/2' || E'\n'
  || '[2026-06-01, open) retired sqltest_ep_1/2' || E'\n'
  || '[2026-06-01, open) in sqltest_ep_1/2',
  'a swap retires the old meter and puts the new one at its target'
);

SELECT pg_temp.is(
  pg_temp.target_history('sqltest_ep_1', 2),
  '[2026-01-01, 2026-06-01) in elite_440 endpoint' || E'\n'
  || '[2026-06-01, open) in elite_500 endpoint',
  'a new meter of another model is the target''s change of profile'
);

SELECT pg_temp.is(
  (SELECT format('%s %s %s', old_serial, new_serial, swapped_at) FROM registry.meter_swaps),
  'SQLREG-0002 SQLREG-0003 2026-06-01 00:00:00+00',
  'the swap is recorded'
);

SELECT pg_temp.target('sqltest_ep_1', 9, '2026-03-01Z');

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '23P01', 'refused: ' || q)
FROM unnest(ARRAY[
  -- unit id 1 on sqltest_ep_1 is SQLREG-0001's until 2026-03-01
  $q$SELECT admin.register_meter(serial => 'SQLREG-0009', valid_from => '2026-02-15Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 1)$q$,
  -- back-dated into a period in which SQLREG-0002 holds unit id 2
  $q$SELECT admin.change_meter(serial => 'SQLREG-0001', valid_from => '2026-02-15Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 2)$q$,
  -- its targets are still in service
  $q$SELECT admin.retire_endpoint(endpoint_id => 'sqltest_ep_1', valid_from => '2026-07-01Z')$q$,
  -- before the endpoint was registered
  $q$SELECT pg_temp.target('sqltest_ep_1', 10, '2025-01-01Z')$q$,
  -- SQLREG-0003 is still in service there
  $q$SELECT admin.retire_target(endpoint_id => 'sqltest_ep_1', unit_id => 2,
       valid_from => '2026-07-01Z')$q$,
  -- back-dated under SQLREG-0001
  $q$SELECT admin.retire_target(endpoint_id => 'sqltest_ep_1', unit_id => 1,
       valid_from => '2026-02-15Z')$q$,
  -- the target was retired on 2026-05-01
  $q$SELECT admin.register_meter(serial => 'SQLREG-0009', valid_from => '2026-06-01Z',
       endpoint_id => 'sqltest_ep_2', unit_id => 6)$q$,
  -- before the target was registered
  $q$SELECT admin.register_meter(serial => 'SQLREG-0009', valid_from => '2026-02-01Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 9)$q$,
  -- the same address on the same collector, at the same time
  $q$SELECT pg_temp.endpoint('sqltest_ep_3', '2026-02-01Z', 'sqltest_reg_a', '10.0.0.21')$q$
]) q;

SELECT pg_temp.ok(
  pg_temp.sqlstate_as(
    'postgres',
    $q$SELECT pg_temp.endpoint('sqltest_ep_3', '2026-02-01Z', 'sqltest_reg_b', '10.0.0.21')$q$
  )
  = '00000',
  'the same address on another collector is another endpoint'
);

SELECT pg_temp.ok(
  pg_temp.sqlstate_as(
    'postgres',
    $q$SELECT pg_temp.target('sqltest_ep_1', 11, '2026-01-01Z')$q$
  ) = '00000',
  'a target needs no meter'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), 'P0001', 'refused: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.retire_meter(serial => 'SQLREG-0001', valid_from => '2026-12-01Z')$q$,
  $q$SELECT admin.change_meter(serial => 'SQLREG-NONE', valid_from => '2026-01-01Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 9)$q$,
  $q$SELECT admin.change_meter(serial => 'SQLREG-0001', valid_from => '2026-12-01Z',
       endpoint_id => 'sqltest_ep_1', unit_id => 99)$q$,
  $q$SELECT admin.retire_target(endpoint_id => 'sqltest_ep_2', unit_id => 6,
       valid_from => '2026-12-01Z')$q$,
  $q$SELECT admin.change_target(endpoint_id => 'sqltest_ep_1', unit_id => 98,
       valid_from => '2026-01-01Z', profile => 'elite_440', interval_ms => NULL, retry_ms => NULL)$q$
]) q;

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '23514', 'out of range: ' || q)
FROM unnest(ARRAY[
  $q$SELECT pg_temp.target('sqltest_ep_1', 248, '2026-01-01Z')$q$,
  $q$SELECT admin.register_target(endpoint_id => 'sqltest_ep_1', unit_id => 12,
       valid_from => '2026-01-01Z', profile => 'elite_440', interval_ms => 0, retry_ms => NULL)$q$,
  $q$SELECT admin.register_target(endpoint_id => 'sqltest_ep_1', unit_id => 12,
       valid_from => '2026-01-01Z', profile => 'Elite_440', interval_ms => NULL, retry_ms => NULL)$q$,
  $q$SELECT pg_temp.target('sqltest_ep_1', 12, 'infinity')$q$,
  $q$SELECT admin.register_meter(serial => 'SQLREG-0010', valid_from => 'infinity',
       endpoint_id => 'sqltest_ep_1', unit_id => 2)$q$,
  -- max_timeouts is for Modbus TCP only
  $q$SELECT admin.change_endpoint(
       endpoint_id => 'sqltest_ep_2', valid_from => '2026-07-01Z', collector_id => 'sqltest_reg_b',
       host => '10.1.0.5', port => 502, framing => 'rtu_over_tcp', polled_by_other_system => false,
       timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
       reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000, interval_ms => 900000,
       retry_ms => 1800000, copy => false, trailing_crc => false, adjust_clocks => false)$q$,
  -- an interval that does not divide a day has no slots from midnight
  $q$SELECT admin.change_endpoint(
       endpoint_id => 'sqltest_ep_2', valid_from => '2026-07-01Z', collector_id => 'sqltest_reg_b',
       host => '10.1.0.5', port => 502, framing => 'rtu_over_tcp', polled_by_other_system => false,
       timeout_ms => 1000, max_timeouts => NULL, retries => 2, busy_backoff_ms => 500,
       reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000, interval_ms => 420000,
       retry_ms => 1800000, copy => false, trailing_crc => false, adjust_clocks => false)$q$,
  $q$SELECT admin.change_target(endpoint_id => 'sqltest_ep_1', unit_id => 9,
       valid_from => '2026-07-01Z', profile => 'elite_440', interval_ms => 7, retry_ms => NULL)$q$,
  $q$SELECT admin.change_target(endpoint_id => 'sqltest_ep_1', unit_id => 9,
       valid_from => '2026-07-01Z', profile => 'elite_440', interval_ms => NULL, retry_ms => 0)$q$
]) q;

-- Retry intervals: stated by every change of an endpoint and of a target, a
-- target's NULL for its endpoint's; a retired one keeps its own.
SELECT admin.change_target(
  endpoint_id => 'sqltest_ep_2', unit_id => 5,
  valid_from => '2026-02-01Z', profile => 'elite_440', interval_ms => NULL, retry_ms => 4200007
);
SELECT
  admin.retire_target(endpoint_id => 'sqltest_ep_2', unit_id => 5, valid_from => '2026-03-01Z');

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '%s %s %s', valid_from::date,
      CASE WHEN in_service THEN 'in' ELSE 'retired' END,
      coalesce(retry_ms::text, 'endpoint')
    ),
    ', ' ORDER BY valid_from)
  FROM registry.target_history
  WHERE endpoint_id = 'sqltest_ep_2' AND unit_id = 5),
  '2026-01-01 in endpoint, 2026-02-01 in 4200007, 2026-03-01 retired 4200007',
  'a target''s retry interval is its endpoint''s until it has its own, which need not divide '
  || 'a day; a retired target keeps it'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', valid_from::date, retry_ms), ', ' ORDER BY valid_from)
    FROM registry.endpoint_history
    WHERE endpoint_id = 'sqltest_ep_copy'
  ),
  '2026-01-01 1800000, 2026-03-01 1800000, 2026-04-01 1800000',
  'an endpoint''s retry interval is in its history, and a retired one keeps it'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '42883', 'retry_ms left out: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.change_endpoint(
       endpoint_id => 'sqltest_ep_copy', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_a',
       host => '10.0.0.29', port => 502, framing => 'tcp', polled_by_other_system => false,
       timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
       reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000,
       interval_ms => 900000, copy => false, trailing_crc => false, adjust_clocks => false)$q$,
  $q$SELECT admin.register_endpoint(
       endpoint_id => 'sqltest_ep_noretry', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_a',
       host => '10.0.0.30', port => 502, framing => 'tcp', polled_by_other_system => false,
       timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
       reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000,
       interval_ms => 900000)$q$,
  $q$SELECT admin.change_target(endpoint_id => 'sqltest_ep_1', unit_id => 9,
       valid_from => '2026-07-01Z', profile => 'elite_440', interval_ms => NULL)$q$,
  $q$SELECT admin.register_target(endpoint_id => 'sqltest_ep_1', unit_id => 13,
       valid_from => '2026-07-01Z', profile => 'elite_440', interval_ms => NULL)$q$
]) q;

SELECT pg_temp.is(
  pg_temp.sqlstate_as('postgres', $q$SELECT admin.change_endpoint(
    endpoint_id => 'sqltest_ep_copy', valid_from => '2026-05-01Z', collector_id => 'sqltest_reg_a',
    host => '10.0.0.29', port => 502, framing => 'tcp', polled_by_other_system => false,
    timeout_ms => 1000, max_timeouts => 3, retries => 2, busy_backoff_ms => 500,
    reconnect_backoff_min_ms => 1000, reconnect_backoff_max_ms => 60000,
    interval_ms => 900000, retry_ms => NULL, copy => false, trailing_crc => false, adjust_clocks => false)$q$),
  '23502',
  'an endpoint''s change with retry_ms NULL is refused'
);

-- A collector's copy window, by its local wall clock.
SELECT admin.set_copy_window(
  collector_id => 'sqltest_reg_a', valid_from => '2026-01-01Z',
  start_time => '02:00', end_time => '03:00'
);
SELECT admin.set_copy_window(
  collector_id => 'sqltest_reg_a', valid_from => '2026-03-01Z',
  start_time => '23:30', end_time => '00:30'
);
SELECT admin.set_copy_window(
  collector_id => 'sqltest_reg_a', valid_from => '2026-03-01Z',
  start_time => '23:00', end_time => '00:30'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '[%s, %s) %s-%s', valid_from::date,
      coalesce(valid_to::date::text, 'open'), start_time, end_time
    ),
    ', ' ORDER BY valid_from)
  FROM registry.copy_window_history
  WHERE collector_id = 'sqltest_reg_a'),
  '[2026-01-01, 2026-03-01) 02:00:00-03:00:00, [2026-03-01, open) 23:00:00-00:30:00',
  'a collector''s copy window holds from its valid_from until the next, across midnight too; '
  || 'of two from one valid_from, the one recorded last'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), '23514', 'out of range: ' || q)
FROM unnest(ARRAY[
  $q$SELECT admin.set_copy_window(collector_id => 'sqltest_reg_b', valid_from => '2026-01-01Z',
       start_time => '24:00', end_time => '03:00')$q$,
  $q$SELECT admin.set_copy_window(collector_id => 'sqltest_reg_b', valid_from => '2026-01-01Z',
       start_time => '02:00', end_time => '03:00:30')$q$,
  $q$SELECT admin.set_copy_window(collector_id => 'sqltest_reg_b', valid_from => '2026-01-01Z',
       start_time => '02:00', end_time => '02:00')$q$,
  $q$SELECT admin.set_copy_window(collector_id => 'sqltest_reg_b', valid_from => 'infinity',
       start_time => '02:00', end_time => '03:00')$q$
]) q;

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), 'P0001', 'the owner is refused: ' || q)
FROM unnest(ARRAY[
  'UPDATE registry.meter_versions SET unit_id = 7',
  'DELETE FROM registry.meter_versions',
  'TRUNCATE registry.meter_versions',
  'UPDATE registry.target_versions SET profile = $$elite_500$$',
  'DELETE FROM registry.target_versions',
  'TRUNCATE registry.target_versions',
  'DELETE FROM registry.targets',
  'UPDATE registry.endpoint_versions SET host = $$x$$',
  'DELETE FROM registry.endpoint_versions',
  'DELETE FROM registry.meters',
  'DELETE FROM registry.endpoints',
  'DELETE FROM registry.meter_swaps',
  'UPDATE registry.copy_window_versions SET start_time = $$04:00$$',
  'DELETE FROM registry.copy_window_versions',
  'TRUNCATE registry.copy_window_versions'
]) q;

ROLLBACK;
