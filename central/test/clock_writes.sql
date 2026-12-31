-- What ingest stores of batch.v1's clock writes and the adjust clock check,
-- never twice, and what it refuses.

\ir lib/assert.sql
\set basic `cat ../contract/fixtures/batch.v1.basic.json`

BEGIN;

SELECT admin.create_collector('sqltest_cw_a');
SELECT admin.create_collector('sqltest_cw_b');

-- A batch with id, the clock check made before the writes, and two writes:
-- unit 1's confirmed and read after, unit 3's refused.
CREATE FUNCTION pg_temp.written(basic jsonb, id text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT basic || jsonb_build_object(
    'batch_id', id,
    'clock_checks', '[
      {"trigger": "adjust", "server": "pool.ntp.org", "outcome": "timeout",
       "t1": "2026-11-01T00:00:01Z", "t4": "2026-11-01T00:00:03Z"}]'::jsonb,
    'meter_clock_reads', '[
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 1,
       "meter_serial": "SIM-445-0001", "profile": "elite_440", "profile_version": 3,
       "meter_time": "2026-11-01T05:58:49", "collector_at": "2026-11-01T00:00:04Z"},
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 1,
       "meter_serial": "SIM-445-0001", "profile": "elite_440", "profile_version": 3,
       "meter_time": "2026-11-01T05:56:50", "collector_at": "2026-11-01T00:00:05Z"},
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 3,
       "meter_serial": "SIM-500-0001", "profile": "elite_500", "profile_version": 4,
       "meter_time": "2026-11-01T05:31:07", "collector_at": "2026-11-01T00:00:06Z"}]'::jsonb,
    'clock_writes', '[
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 1,
       "meter_serial": "SIM-445-0001", "kind": "adjust", "written": "2026-11-01T05:56:49",
       "sent_at": "2026-11-01T00:00:04.25Z", "reason": null, "exception_code": null,
       "detail": null, "read_before_at": "2026-11-01T00:00:04Z",
       "read_after_at": "2026-11-01T05:30:05+05:30"},
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 3,
       "meter_serial": "SIM-500-0001", "kind": "small_set", "written": "2026-11-01T00:00:06",
       "sent_at": "2026-11-01T00:00:06.25Z", "reason": "exception", "exception_code": 3,
       "detail": null, "read_before_at": "2026-11-01T00:00:06Z", "read_after_at": null}]'::jsonb)
$$;

SELECT pg_temp.is(
  (
    SELECT (a -> 'clock_writes') || jsonb_build_object('checks', a #> '{clock_checks,inserted}')
    FROM pg_temp.ingest_as(
      'collector_sqltest_cw_a', pg_temp.written(:'basic', 'c0c0c0c0-c0c0-4c0c-8c0c-c0c0c0c0c0c0')
    ) a
  ),
  '{"received": 2, "inserted": 2, "duplicate": 0, "conflicting": 0, "checks": 1}',
  'a batch''s clock writes and its adjust clock check are stored, and the answer counts them'
);

SELECT pg_temp.is(
  (
    SELECT
      string_agg(
        format(
          '%s:%s %s %s %s %s %s %s %s %s %s %s', endpoint_host, endpoint_port, unit_id,
          meter_serial, kind, written, sent_at, coalesce(reason::text, '-'),
          coalesce(exception_code::text, '-'), read_before_at, coalesce(read_after_at::text, '-'),
          collector_id
        ), '; '
        ORDER BY sent_at
      )
    FROM store.clock_writes
  ),
  '10.0.0.21:502 1 SIM-445-0001 adjust 2026-11-01 05:56:49 2026-11-01 00:00:04.25+00 - - '
  || '2026-11-01 00:00:04+00 2026-11-01 00:00:05+00 sqltest_cw_a; '
  || '10.0.0.21:502 3 SIM-500-0001 small_set 2026-11-01 00:00:06 2026-11-01 00:00:06.25+00 '
  || 'exception 3 2026-11-01 00:00:06+00 - sqltest_cw_a',
  'each write is kept as sent, with the reads either side of it and what the meter answered'
);

SELECT pg_temp.is(
  (SELECT string_agg(trigger::text, ', ') FROM store.clock_checks),
  'adjust',
  'the check made before a write keeps its trigger'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_cw_a', pg_temp.written(:'basic', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1')
  ) -> 'clock_writes',
  '{"received": 2, "inserted": 0, "duplicate": 2, "conflicting": 0}',
  'writes already stored are not stored again from another batch'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_cw_a',
    pg_temp.changed(
      pg_temp.written(:'basic', 'c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2'),
      '{"path": ["clock_writes", 0, "written"], "value": "2026-11-01T05:56:50"}'
    )
  ) -> 'clock_writes',
  '{"received": 2, "inserted": 0, "duplicate": 1, "conflicting": 1}',
  'a write that differs from the stored one is conflicting'
);

SELECT pg_temp.is(
  (SELECT string_agg(written::text, ', ' ORDER BY sent_at) FROM store.clock_writes),
  '2026-11-01 05:56:49, 2026-11-01 00:00:06',
  'and the stored one stands'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_cw_b', pg_temp.written(:'basic', 'c3c3c3c3-c3c3-4c3c-8c3c-c3c3c3c3c3c3')
  ) -> 'clock_writes',
  '{"received": 2, "inserted": 2, "duplicate": 0, "conflicting": 0}',
  'the same address and time under another collector is another write'
);

-- {what differs, change, the refusal}
SELECT
  pg_temp.is(
    pg_temp.ingest_error(
      'collector_sqltest_cw_a',
      pg_temp.changed(
        pg_temp.written(:'basic', 'c4c4c4c4-c4c4-4c4c-8c4c-c4c4c4c4c4c4'), change::jsonb
      )
    ),
    format(
      'PT422: batch rejected: batch.clock_writes[%s].%s is not the time of a meter clock read of '
      || 'this meter in the batch', i, field
    ),
    'refused, naming the field: ' || what
  )
FROM (
  VALUES
  (
    'no read then',
    '{"path": ["clock_writes", 0, "read_before_at"], "value": "2026-11-01T00:00:03Z"}',
    0, 'read_before_at'
  ),
  (
    'no read after then',
    '{"path": ["clock_writes", 0, "read_after_at"], "value": "2026-11-01T00:00:09Z"}',
    0, 'read_after_at'
  ),
  (
    'another meter''s read',
    '{"path": ["clock_writes", 1, "read_after_at"], "value": "2026-11-01T00:00:05Z"}',
    1, 'read_after_at'
  ),
  (
    'another serial', '{"path": ["clock_writes", 1, "meter_serial"], "value": "SIM-500-0002"}',
    1, 'read_before_at'
  )
) c (what, change, i, field);

SELECT pg_temp.is(
  (
    SELECT count(*) FROM store.batches
    WHERE batch_id = 'c4c4c4c4-c4c4-4c4c-8c4c-c4c4c4c4c4c4'
  ),
  0::bigint,
  'and nothing of their batches is stored'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', format($$
    INSERT INTO store.clock_writes
    SELECT collector_id, endpoint_host, endpoint_port, unit_id, sent_at + interval '1 second',
           meter_serial, kind, written, %s, read_before_at, NULL, batch_id
    FROM store.clock_writes LIMIT 1$$, answer)), '23514', 'the store refuses ' || what)
FROM (
  VALUES
  ('a confirmed write with an exception code', 'NULL, 3, NULL'),
  ('a confirmed write with a detail', $$NULL, NULL, 'x'$$),
  ('an exception without its code', $$'exception', NULL, NULL$$),
  ('a timeout with an exception code', $$'timeout', 3, NULL$$)
) c (what, answer);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), 'P0001', 'the owner is refused: ' || q)
FROM unnest(ARRAY[
  $q$UPDATE store.clock_writes SET written = '2000-01-01'$q$,
  'DELETE FROM store.clock_writes',
  'TRUNCATE store.clock_writes'
]) q;

ROLLBACK;
