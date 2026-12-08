-- migrate:up

-- Per registered endpoint, as registered now, and per UTC day of the last 14,
-- today's part included: the reads due at each address it had while in
-- service that day, taken and missed, counted as in health.endpoints; the
-- units due (in service, with a profile, at the endpoint while it was in
-- service and not polled by another system) and the units with a reading;
-- and whether it was in service, and polled by another system while in
-- service, for any part of the day. A day before it was registered has no
-- row. Facts only: what they mean is the reader's to judge.
-- contract: central/test/endpoints.sql
CREATE VIEW health.endpoint_days AS
  WITH w AS (
    SELECT (now() AT TIME ZONE 'UTC')::date - 13 AS first,
           (now() AT TIME ZONE 'UTC')::date AS last
  ),
  days AS (
    SELECT d::date AS day,
           tstzrange(d AT TIME ZONE 'UTC', (d + interval '1 day') AT TIME ZONE 'UTC') AS span
    FROM w CROSS JOIN generate_series(w.first, w.last, interval '1 day') d
  ),
  -- Each version of an endpoint over the part of a day it held.
  spans AS MATERIALIZED (
    SELECT h.endpoint_id, d.day, h.in_service, h.polled_by_other_system, h.period * d.span AS span
    FROM registry.endpoint_history h
    JOIN days d ON h.period && d.span
  ),
  -- Each address an endpoint had while in service, over the part of the 14
  -- days it had it, one lookup per address rather than per day. An open
  -- period is bounded only below, as in health.endpoints: a range bounded on
  -- both sides looked selective enough that the planner took the time index
  -- and filtered every endpoint's reads by address. A read stamped past
  -- today falls on no day's row.
  periods AS MATERIALIZED (
    SELECT h.endpoint_id, h.collector_id, h.host, h.port,
           greatest(lower(h.period), w.first AT TIME ZONE 'UTC') AS since,
           upper(h.period) AS until
    FROM registry.endpoint_history h
    CROSS JOIN w
    WHERE h.in_service AND h.period && tstzrange(w.first AT TIME ZONE 'UTC', NULL)
  ),
  answered AS (
    SELECT p.endpoint_id, r.day, sum(r.n) AS readings, count(DISTINCT r.unit_id) AS units
    FROM periods p
    CROSS JOIN LATERAL (
      SELECT (r.read_at AT TIME ZONE 'UTC')::date AS day, r.unit_id, count(*) AS n
      FROM store.readings r
      WHERE (r.collector_id, r.endpoint_host, r.endpoint_port) = (p.collector_id, p.host, p.port)
        AND r.read_at >= p.since AND (p.until IS NULL OR r.read_at < p.until)
      GROUP BY 1, 2
    ) r
    GROUP BY p.endpoint_id, r.day
  ),
  missed AS (
    SELECT p.endpoint_id, m.day, m.reason, sum(m.n) AS n
    FROM periods p
    CROSS JOIN LATERAL (
      SELECT (x.read_at AT TIME ZONE 'UTC')::date AS day, x.reason, count(*) AS n
      FROM store.missed_reads x
      WHERE (x.collector_id, x.endpoint_host, x.endpoint_port) = (p.collector_id, p.host, p.port)
        AND x.read_at >= p.since AND (p.until IS NULL OR x.read_at < p.until)
      GROUP BY 1, 2
    ) m
    GROUP BY p.endpoint_id, m.day, m.reason
  ),
  failures AS (
    SELECT m.endpoint_id, m.day, sum(m.n) AS missed_reads,
           coalesce(sum(m.n) FILTER (WHERE m.reason NOT IN ('decode', 'profile_mismatch')), 0)
             AS failed_reads,
           jsonb_object_agg(m.reason::text, m.n) AS missed_by_reason
    FROM missed m
    GROUP BY m.endpoint_id, m.day
  ),
  due AS (
    SELECT s.endpoint_id, s.day, count(DISTINCT g.unit_id) AS units
    FROM spans s
    JOIN registry.target_history g ON g.endpoint_id = s.endpoint_id AND g.period && s.span
    WHERE s.in_service AND NOT s.polled_by_other_system AND g.in_service
      AND g.profile IS NOT NULL
    GROUP BY s.endpoint_id, s.day
  ),
  state AS (
    SELECT s.endpoint_id, s.day, bool_or(s.in_service) AS in_service,
           coalesce(bool_or(s.polled_by_other_system) FILTER (WHERE s.in_service), false)
             AS polled_by_other_system
    FROM spans s
    GROUP BY s.endpoint_id, s.day
  )
  SELECT e.endpoint_id, e.collector_id, e.host, e.port, s.day, s.in_service,
         s.polled_by_other_system, coalesce(u.units, 0) AS units_due,
         coalesce(a.units, 0) AS units_answered, coalesce(a.readings, 0) AS readings,
         coalesce(f.missed_reads, 0) AS missed_reads, coalesce(f.failed_reads, 0) AS failed_reads,
         coalesce(f.missed_by_reason, '{}') AS missed_by_reason
  FROM registry.endpoint_history e
  JOIN state s USING (endpoint_id)
  LEFT JOIN due u USING (endpoint_id, day)
  LEFT JOIN answered a USING (endpoint_id, day)
  LEFT JOIN failures f USING (endpoint_id, day)
  WHERE e.period @> now();

GRANT SELECT ON TABLE health.endpoint_days TO monitor;

-- migrate:down
-- Forward only. Undo with a new migration.
