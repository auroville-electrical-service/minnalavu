-- migrate:up

-- Per cumulative reading lower than the cumulative reading before it of the
-- same serial and register: both readings, each with its unit, its batch's
-- clock claim (clock_source, clock_last_sync_at) and whether an answered
-- clock check grounds it (not in store.ungrounded_readings). Values are
-- compared exactly, Wh against kWh by ×1000 (varh, kvarh alike). A drop is
-- suspect where neither reading is grounded: then it may be the clock, not
-- the meter. The OS's claim is shown, never judged by.
-- The reading before is found newest first on the readings key, and the
-- search stops at the first cumulative one: the kind is a scalar subquery so
-- the planner cannot make it a join, which would fetch every earlier reading
-- of the register and sort them (23 s of health.problems' 39 s on a store
-- of a few weeks' readings from ~400 meters).
-- contract: central/test/energy.sql
CREATE OR REPLACE VIEW store.energy_drops AS
  SELECT r.meter_serial, r.register_key,
         p.read_at AS previous_read_at, p.value AS previous_value, p.unit AS previous_unit,
         p.collector_id AS previous_collector_id, p.batch_id AS previous_batch_id,
         p.clock_source AS previous_clock_source,
         p.clock_last_sync_at AS previous_clock_last_sync_at,
         p.grounded AS previous_grounded,
         r.read_at, r.value, rr.unit, r.collector_id, r.batch_id,
         rb.clock_source, rb.clock_last_sync_at, g.grounded,
         NOT (p.grounded OR g.grounded) AS suspect
  FROM store.readings r
  JOIN store.profile_registers rr
    ON (rr.profile, rr.version, rr.register_key) = (r.profile, r.profile_version, r.register_key)
  JOIN store.batches rb ON rb.batch_id = r.batch_id
  CROSS JOIN LATERAL (
    SELECT NOT EXISTS (SELECT FROM store.ungrounded_readings u
                       WHERE (u.meter_serial, u.register_key, u.read_at)
                             = (r.meter_serial, r.register_key, r.read_at)) AS grounded
  ) g
  CROSS JOIN LATERAL (
    SELECT q.read_at, q.value, qr.unit, q.collector_id, q.batch_id, qb.clock_source,
           qb.clock_last_sync_at,
           NOT EXISTS (SELECT FROM store.ungrounded_readings u
                       WHERE (u.meter_serial, u.register_key, u.read_at)
                             = (q.meter_serial, q.register_key, q.read_at)) AS grounded
    FROM (
      SELECT q.* FROM store.readings q
      WHERE q.meter_serial = r.meter_serial AND q.register_key = r.register_key
        AND q.read_at < r.read_at
        AND (SELECT k.kind FROM store.profile_registers k
             WHERE (k.profile, k.version, k.register_key)
                   = (q.profile, q.profile_version, q.register_key)) = 'cumulative'
      ORDER BY q.read_at DESC
      LIMIT 1
    ) q
    JOIN store.profile_registers qr
      ON (qr.profile, qr.version, qr.register_key) = (q.profile, q.profile_version, q.register_key)
    JOIN store.batches qb ON qb.batch_id = q.batch_id
  ) p
  WHERE rr.kind = 'cumulative'
    AND r.value * CASE WHEN rr.unit IN ('kWh', 'kvarh') THEN 1000 ELSE 1 END
        < p.value * CASE WHEN p.unit IN ('kWh', 'kvarh') THEN 1000 ELSE 1 END;

-- migrate:down
-- Forward only. Undo with a new migration.
