-- What ingest stores of batch.v1's UTC offset reads, never twice, and what the
-- table refuses.

\ir lib/assert.sql
\set basic `cat ../contract/fixtures/batch.v1.basic.json`

BEGIN;

SELECT admin.create_collector('sqltest_uo_a');
SELECT admin.create_collector('sqltest_uo_b');

-- A batch with id and two reads: unit 3's offset, and unit 4's refusal.
CREATE FUNCTION pg_temp.offsets(basic jsonb, id text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT basic || jsonb_build_object(
    'batch_id', id,
    'utc_offset_reads', '[
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 3,
       "meter_serial": "SIM-500-0001", "read_at": "2026-11-01T00:00:04.25Z",
       "utc_offset_s": 19800, "reason": null, "exception_code": null, "detail": null},
      {"endpoint": {"host": "10.0.0.21", "port": 502}, "unit_id": 4,
       "meter_serial": "SIM-500-0002", "read_at": "2026-11-01T05:30:05+05:30",
       "utc_offset_s": null, "reason": "exception", "exception_code": 1,
       "detail": null}]'::jsonb)
$$;

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_uo_a', pg_temp.offsets(:'basic', 'd0d0d0d0-d0d0-4d0d-8d0d-d0d0d0d0d0d0')
  ) -> 'utc_offset_reads',
  '{"received": 2, "inserted": 2, "duplicate": 0, "conflicting": 0}',
  'a batch''s UTC offset reads are stored, and the answer counts them'
);

SELECT pg_temp.is(
  (
    SELECT
      string_agg(
        format(
          '%s:%s %s %s %s %s %s %s %s', endpoint_host, endpoint_port, unit_id, meter_serial,
          read_at, coalesce(utc_offset_s::text, '-'), coalesce(reason::text, '-'),
          coalesce(exception_code::text, '-'), collector_id
        ), '; '
        ORDER BY read_at
      )
    FROM store.utc_offset_reads
  ),
  '10.0.0.21:502 3 SIM-500-0001 2026-11-01 00:00:04.25+00 19800 - - sqltest_uo_a; '
  || '10.0.0.21:502 4 SIM-500-0002 2026-11-01 00:00:05+00 - exception 1 sqltest_uo_a',
  'each read is kept as sent, answered or not'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_uo_a', pg_temp.offsets(:'basic', 'd1d1d1d1-d1d1-4d1d-8d1d-d1d1d1d1d1d1')
  ) -> 'utc_offset_reads',
  '{"received": 2, "inserted": 0, "duplicate": 2, "conflicting": 0}',
  'reads already stored are not stored again from another batch'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_uo_a',
    pg_temp.changed(
      pg_temp.offsets(:'basic', 'd2d2d2d2-d2d2-4d2d-8d2d-d2d2d2d2d2d2'),
      '{"path": ["utc_offset_reads", 0, "utc_offset_s"], "value": 0}'
    )
  ) -> 'utc_offset_reads',
  '{"received": 2, "inserted": 0, "duplicate": 1, "conflicting": 1}',
  'a read that differs from the stored one is conflicting'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(coalesce(utc_offset_s::text, '-'), ', ' ORDER BY read_at)
    FROM store.utc_offset_reads
  ),
  '19800, -',
  'and the stored one stands'
);

SELECT pg_temp.is(
  pg_temp.ingest_as(
    'collector_sqltest_uo_b', pg_temp.offsets(:'basic', 'd3d3d3d3-d3d3-4d3d-8d3d-d3d3d3d3d3d3')
  ) -> 'utc_offset_reads',
  '{"received": 2, "inserted": 2, "duplicate": 0, "conflicting": 0}',
  'the same address and time under another collector is another read'
);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', format($$
    INSERT INTO store.utc_offset_reads
    SELECT collector_id, endpoint_host, endpoint_port, unit_id, read_at + interval '1 second',
           meter_serial, %s, batch_id
    FROM store.utc_offset_reads LIMIT 1$$, answer)), '23514', 'the store refuses ' || what)
FROM (
  VALUES
  ('neither an offset nor a reason', 'NULL, NULL, NULL, NULL'),
  ('an offset and a reason', $$0, 'timeout', NULL, NULL$$),
  ('an exception without its code', $$NULL, 'exception', NULL, NULL$$),
  ('a timeout with an exception code', $$NULL, 'timeout', 1, NULL$$),
  ('an offset with a detail', $$0, NULL, NULL, 'x'$$)
) c (what, answer);

SELECT pg_temp.is(pg_temp.sqlstate_as('postgres', q), 'P0001', 'the owner is refused: ' || q)
FROM unnest(ARRAY[
  'UPDATE store.utc_offset_reads SET utc_offset_s = 0',
  'DELETE FROM store.utc_offset_reads',
  'TRUNCATE store.utc_offset_reads'
]) q;

ROLLBACK;
