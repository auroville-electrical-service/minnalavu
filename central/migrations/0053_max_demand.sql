-- migrate:up

-- The checks below scan their tables under an exclusive lock, which squawk
-- warns of. That is accepted: the catalog is small, and while stored_entries
-- is scanned a collector's upload waits or fails, and it buffers and resends.
-- squawk-ignore-file constraint-missing-not-valid
SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '10min';

-- A demand quantity is kept in max_demand, and max_demand keeps nothing else.
-- contract: central/test/profiles.sql
ALTER TABLE store.profile_stored
ADD CONSTRAINT profile_stored_demand_only_in_max_demand CHECK (
  (store = 'max_demand') = (kind = 'demand')
);

-- A current maximum demand is read with no selector, so it has no slot; every
-- other entry has one. The tables held a slot on every row until now, so the
-- check holds of every row, and collectors buffer through the lock it takes.
-- contract: central/test/stored.sql
-- Every reader of slot (health.stored_entries) takes it as evidence only.
-- squawk-ignore ban-drop-not-null
ALTER TABLE store.stored_entries ALTER COLUMN slot DROP NOT NULL;
ALTER TABLE store.stored_entries
ADD CONSTRAINT stored_entries_slot CHECK (slot IS NOT NULL OR store = 'max_demand');
-- squawk-ignore ban-drop-not-null
ALTER TABLE store.stored_entry_conflicts ALTER COLUMN slot DROP NOT NULL;
ALTER TABLE store.stored_entry_conflicts
ADD CONSTRAINT stored_entries_slot CHECK (slot IS NOT NULL OR store = 'max_demand');

COMMENT ON COLUMN store.stored_entries.slot IS 'The selector value it was read at: evidence of the copy, never part of the key. NULL only for a current maximum demand, read with no selector.';

-- A load-survey entry carries its interval; no other entry has one. A current
-- maximum demand may leave out its slot; no other entry may.
-- contract: central/test/schema.sql
CREATE OR REPLACE FUNCTION store.check_stored_entry(v jsonb, path text) RETURNS void
LANGUAGE plpgsql
AS $_$
DECLARE
  fields text[] := ARRAY[
    'endpoint', 'unit_id', 'meter_serial', 'product_code', 'profile', 'profile_version', 'store',
    'meter_time', 'register_key', 'value', 'copied_at'];
BEGIN
  PERFORM store.check_object(v, path, fields, ARRAY['slot', 'interval_s', 'request_id']);
  PERFORM store.check_enum(v -> 'store', path || '.store',
    enum_range(NULL::store.stored_store)::text[]);
  IF v ->> 'store' = 'load_survey' THEN
    PERFORM store.check_object(v, path, fields || ARRAY['slot', 'interval_s'],
      ARRAY['request_id']);
    PERFORM store.check_integer(v -> 'interval_s', path || '.interval_s', 1, 86400);
  ELSIF v ->> 'store' = 'max_demand' THEN
    PERFORM store.check_object(v, path, fields, ARRAY['slot', 'request_id']);
  ELSE
    PERFORM store.check_object(v, path, fields || ARRAY['slot'], ARRAY['request_id']);
  END IF;
  PERFORM store.check_copied_meter(v, path);
  PERFORM store.check_string(v -> 'product_code', path || '.product_code', 2147483647);
  PERFORM store.check_string(v -> 'register_key', path || '.register_key', 2147483647);
  PERFORM store.check_match(v -> 'value', path || '.value', '^-?[0-9]+(\.[0-9]+)?$',
    'a decimal string such as "1234.56"');
  IF v ? 'slot' THEN
    PERFORM store.check_integer(v -> 'slot', path || '.slot', 0, 65535);
  END IF;
  PERFORM store.check_time(v -> 'copied_at', path || '.copied_at', 6, 'microseconds');
  IF v ? 'request_id' THEN
    PERFORM store.check_uuid(v -> 'request_id', path || '.request_id');
  END IF;
END
$_$;

-- A fill result names a store a fill can copy: never max_demand.
-- contract: central/test/schema.sql
CREATE OR REPLACE FUNCTION store.check_fill_result(v jsonb, path text) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM store.check_object(v, path, ARRAY[
    'request_id', 'endpoint', 'unit_id', 'meter_serial', 'store', 'gone_before', 'finished_at']);
  PERFORM store.check_uuid(v -> 'request_id', path || '.request_id');
  PERFORM store.check_object(v -> 'endpoint', path || '.endpoint', ARRAY['host', 'port']);
  PERFORM store.check_string(v -> 'endpoint' -> 'host', path || '.endpoint.host', 2147483647);
  PERFORM store.check_integer(v -> 'endpoint' -> 'port', path || '.endpoint.port', 1, 65535);
  PERFORM store.check_integer(v -> 'unit_id', path || '.unit_id', 1, 247);
  PERFORM store.check_string(v -> 'meter_serial', path || '.meter_serial', 2147483647);
  PERFORM store.check_enum(v -> 'store', path || '.store',
    ARRAY['history', 'snapshot', 'load_survey']);
  IF v -> 'gone_before' <> 'null'::jsonb THEN
    PERFORM store.check_meter_time(v -> 'gone_before', path || '.gone_before');
  END IF;
  PERFORM store.check_time(v -> 'finished_at', path || '.finished_at', 6, 'microseconds');
END
$$;

-- Ask a collector to copy what its meters hold of these stores between two
-- meter-clock times, as the operator. Each meter must be in service now on
-- an endpoint in service now with that collector, copying, and polled by no
-- other system. max_demand is not a store a fill copies: a collector reads it
-- whole at each copy visit. Refused with 22023 otherwise. expires_after is
-- how long the request is offered.
--   SELECT admin.request_fill(collector_id => 'pilot_01', meters => ARRAY['…'],
--     stores => ARRAY['load_survey'], from_time => '2026-10-01', to_time => '2026-11-01',
--     requester => 'operator', expires_after => '3 days');
-- contract: central/test/fills.sql
CREATE OR REPLACE FUNCTION admin.request_fill(
  collector_id text,
  meters text[],
  stores text[],
  from_time timestamp without time zone,
  to_time timestamp without time zone,
  requester text,
  expires_after interval
) RETURNS uuid
LANGUAGE plpgsql
AS $_$
#variable_conflict use_variable
DECLARE
  id uuid;
  strays text;
BEGIN
  IF NOT EXISTS (SELECT FROM store.collectors c WHERE c.id = collector_id) THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('collector %s is not registered', collector_id);
  END IF;
  IF requester IS NULL OR requester !~ '^[^[:cntrl:]]{1,200}$' THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = 'requester must be 1 to 200 characters with no control characters';
  END IF;
  IF coalesce(cardinality(meters), 0) = 0 OR array_position(meters, NULL) IS NOT NULL
     OR cardinality(meters) <> (SELECT count(DISTINCT s) FROM unnest(meters) s) THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = 'meters must name at least one serial, each once, and no NULL';
  END IF;
  IF coalesce(cardinality(stores), 0) = 0 OR array_position(stores, NULL) IS NOT NULL
     OR cardinality(stores) <> (SELECT count(DISTINCT s) FROM unnest(stores) s)
     OR NOT stores <@ ARRAY['history', 'snapshot', 'load_survey'] THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = 'stores must name at least one of history, snapshot, load_survey, each once';
  END IF;
  IF from_time IS NULL OR to_time IS NULL OR from_time >= to_time
     OR date_trunc('second', from_time) <> from_time OR date_trunc('second', to_time) <> to_time THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = 'from_time must be before to_time, both whole seconds of the meters'' clock';
  END IF;
  IF expires_after IS NULL OR expires_after <= interval '0' THEN
    RAISE SQLSTATE '22023' USING MESSAGE = 'expires_after must be a positive interval';
  END IF;

  SELECT string_agg(s, ', ' ORDER BY s) INTO strays
  FROM unnest(meters) s
  WHERE NOT EXISTS (
    SELECT FROM registry.meter_history m
    JOIN registry.endpoint_history e ON e.endpoint_id = m.endpoint_id AND e.period @> now()
    JOIN registry.target_history g
      ON (g.endpoint_id, g.unit_id) = (m.endpoint_id, m.unit_id) AND g.period @> now()
    WHERE m.serial = s AND m.period @> now() AND m.in_service AND e.in_service AND g.in_service
      AND e.collector_id = collector_id AND e.copy AND NOT e.polled_by_other_system);
  IF strays IS NOT NULL THEN
    RAISE SQLSTATE '22023' USING
      MESSAGE = format('meters not copied by collector %s now: %s', collector_id, strays);
  END IF;

  INSERT INTO jobs.requests (collector_id, kind, requester, expires_at)
  VALUES (collector_id, 'fill_copies', requester, now() + expires_after)
  RETURNING request_id INTO id;
  INSERT INTO jobs.request_meters (request_id, serial) SELECT id, s FROM unnest(meters) s;
  INSERT INTO jobs.request_fills (request_id, from_time, to_time) VALUES (id, from_time, to_time);
  INSERT INTO jobs.request_fill_stores (request_id, store)
  SELECT id, s::store.stored_store FROM unnest(stores) s;
  RETURN id;
END
$_$;

-- Holes in what the store holds of each copied meter's stores, as in
-- 0050_baseline.sql, leaving out max_demand: its entries are stamped by
-- each quantity's time of maximum, so an empty day or month is no hole.
--   SELECT * FROM admin.copy_holes(since => '2026-10-01');
-- contract: central/test/fills.sql
CREATE OR REPLACE FUNCTION admin.copy_holes(since timestamp without time zone) RETURNS TABLE (
  serial text,
  store store.stored_store,
  slot_start timestamp without time zone,
  slot_end timestamp without time zone,
  profile text,
  collector_id text,
  endpoint_id text,
  unit_id smallint,
  host text,
  port integer,
  gone boolean,
  pending_request uuid
)
LANGUAGE sql STABLE
AS $$
  WITH w AS (
    SELECT k.serial, s.store, k.profile, k.collector_id, k.endpoint_id, k.unit_id, k.host,
           k.port,
           CASE WHEN s.store = 'history' THEN 'month' ELSE 'day' END AS unit,
           CASE WHEN s.store = 'history' THEN interval '1 month' ELSE interval '1 day' END AS step
    FROM health.copy_targets k
    CROSS JOIN LATERAL (SELECT DISTINCT p.store FROM store.profile_stored p
                        WHERE p.profile = k.profile AND p.store <> 'max_demand') s
    WHERE k.serial IS NOT NULL
  ), b AS (
    SELECT w.*, x.oldest, x.newest
    FROM w
    CROSS JOIN LATERAL (
      SELECT min(o.meter_time) AS oldest, max(n.meter_time) AS newest
      FROM (SELECT DISTINCT p.register_key FROM store.profile_stored p
            WHERE p.profile = w.profile AND p.store = w.store) r
      CROSS JOIN LATERAL (
        SELECT e.meter_time FROM store.stored_entries e
        WHERE (e.meter_serial, e.store, e.register_key) = (w.serial, w.store, r.register_key)
        ORDER BY e.meter_time LIMIT 1) o
      CROSS JOIN LATERAL (
        SELECT e.meter_time FROM store.stored_entries e
        WHERE (e.meter_serial, e.store, e.register_key) = (w.serial, w.store, r.register_key)
        ORDER BY e.meter_time DESC LIMIT 1) n
    ) x
    WHERE x.newest IS NOT NULL
  )
  SELECT b.serial, b.store, d, d + b.step, b.profile, b.collector_id, b.endpoint_id, b.unit_id,
         b.host, b.port,
         EXISTS (
           SELECT FROM jobs.request_fill_results r
           JOIN jobs.request_fills f ON f.request_id = r.request_id
           WHERE (r.meter_serial, r.store) = (b.serial, b.store)
             AND d < r.gone_before AND d + b.step > f.from_time),
         (SELECT f.request_id
          FROM jobs.request_fills f
          JOIN jobs.requests q ON q.request_id = f.request_id
          JOIN jobs.request_meters m ON (m.request_id, m.serial) = (f.request_id, b.serial)
          JOIN jobs.request_fill_stores s ON (s.request_id, s.store) = (f.request_id, b.store)
          WHERE q.expires_at > now() AND d < f.to_time AND d + b.step > f.from_time
            AND NOT EXISTS (SELECT FROM jobs.request_fill_results r
                            WHERE (r.request_id, r.meter_serial, r.store)
                                  = (f.request_id, b.serial, b.store))
          ORDER BY q.requested_at DESC, f.request_id
          LIMIT 1)
  FROM b
  CROSS JOIN LATERAL generate_series(date_trunc(b.unit, greatest(since, b.oldest)),
                                     date_trunc(b.unit, b.newest), b.step) d
  -- LIMIT keeps this a lookup per slot, as in health.missed_snapshots.
  LEFT JOIN LATERAL (
    SELECT true AS held FROM store.stored_entries e
    WHERE e.meter_serial = b.serial AND e.store = b.store
      AND e.meter_time >= d AND e.meter_time < d + b.step
    LIMIT 1
  ) e ON true
  WHERE e.held IS NULL
  ORDER BY b.serial, b.store, d
$$;

-- Every quantity of every maximum demand copied, as first stored, keyed as
-- meter_stores.history is. value is the demand (power, not energy) in its
-- profile version's unit, and meter_time the meter's own local time of that
-- maximum, no zone. A meter keeps one maximum per quantity until its demand
-- reset, and a rising one is a new entry at its own time, so a reader takes
-- the latest entry per quantity in each billing period. conflicts counts the
-- copies under the same key that said otherwise
-- (meter_stores.max_demand_conflicts).
-- contract: central/test/meter_stores.sql, central/test/grants.sql
CREATE VIEW meter_stores.max_demand AS
SELECT
  s.meter_serial, s.register_key, s.meter_time, s.value, q.unit, s.profile,
  s.profile_version, s.product_code, s.copied_at, s.collector_id, b.received_at,
  coalesce(k.conflicts, 0) AS conflicts
FROM store.stored_entries s
JOIN store.profile_stored q
  ON
    (q.profile, q.version, q.store, q.register_key)
    = (s.profile, s.profile_version, s.store, s.register_key)
JOIN store.batches b ON b.batch_id = s.batch_id
LEFT JOIN (
  SELECT meter_serial, register_key, meter_time, count(*) AS conflicts
  FROM store.stored_entry_conflicts
  WHERE store = 'max_demand'
  GROUP BY meter_serial, register_key, meter_time
) k
  ON
    (k.meter_serial, k.register_key, k.meter_time)
    = (s.meter_serial, s.register_key, s.meter_time)
WHERE s.store = 'max_demand';

COMMENT ON VIEW meter_stores.max_demand IS 'Each maximum demand copied, stamped by its own time of maximum: readers take the latest entry per quantity in each billing period.';

GRANT SELECT ON TABLE meter_stores.max_demand TO monitor;

-- Each copy of a maximum demand that said otherwise than the one stored under
-- its key, once per batch that brought it.
CREATE VIEW meter_stores.max_demand_conflicts AS
SELECT
  c.meter_serial, c.register_key, c.meter_time, c.value, q.unit, c.profile,
  c.profile_version, c.product_code, c.copied_at, c.collector_id, c.received_at
FROM store.stored_entry_conflicts c
JOIN store.profile_stored q
  ON
    (q.profile, q.version, q.store, q.register_key)
    = (c.profile, c.profile_version, c.store, c.register_key)
WHERE c.store = 'max_demand';

GRANT SELECT ON TABLE meter_stores.max_demand_conflicts TO monitor;

-- migrate:down
-- Forward only. Undo with a new migration.
