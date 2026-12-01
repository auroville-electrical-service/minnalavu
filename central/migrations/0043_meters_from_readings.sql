-- migrate:up

-- A serial enters the registry only once a reading has carried it: the
-- registry holds what a meter reported, never a number from elsewhere. A
-- target needs no serial to be polled, and every reading carries the one
-- the meter reported, so a meter is registered from its first readings
-- (health.unregistered_serials). Where it was read is not checked here:
-- health.misplaced_serials reports a serial read away from its place.
-- contract: central/test/registry.sql
CREATE FUNCTION registry.require_read(serial text) RETURNS void
    LANGUAGE plpgsql STABLE
    AS $$
#variable_conflict use_variable
BEGIN
  IF NOT EXISTS (SELECT FROM store.readings r WHERE r.meter_serial = serial) THEN
    RAISE EXCEPTION 'no reading has carried serial %', serial
      USING ERRCODE = 'foreign_key_violation',
            HINT = 'Register a meter once it has been read; poll its target without one until then.';
  END IF;
END
$$;

-- Register a meter by serial and place it at a target from valid_from.
-- contract: central/test/registry.sql
CREATE OR REPLACE FUNCTION admin.register_meter(serial text, valid_from timestamp with time zone, endpoint_id text, unit_id integer) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM registry.require_read(serial);
  INSERT INTO registry.meters (serial) VALUES (serial);
  RETURN admin.change_meter(serial, valid_from, endpoint_id, unit_id);
END
$$;

-- The new meter may already be registered (a spare that was in service
-- elsewhere), and must have been read. It takes the old one's target, which
-- keeps its profile: a new meter of another model needs admin.change_target
-- from the same time.
CREATE OR REPLACE FUNCTION admin.swap_meter(old_serial text, new_serial text, swapped_at timestamp with time zone) RETURNS bigint
    LANGUAGE plpgsql
    AS $$
#variable_conflict use_variable
DECLARE
  was registry.meter_history;
BEGIN
  SELECT * INTO was FROM registry.meter_history h
   WHERE h.serial = old_serial AND h.period @> swapped_at AND h.in_service;
  IF was.serial IS NULL THEN
    RAISE EXCEPTION 'meter % is not in service at %', old_serial, swapped_at;
  END IF;
  PERFORM registry.require_read(new_serial);
  PERFORM admin.retire_meter(old_serial, swapped_at);
  INSERT INTO registry.meters (serial) VALUES (new_serial) ON CONFLICT DO NOTHING;
  INSERT INTO registry.meter_swaps (old_serial, new_serial, swapped_at)
  VALUES (old_serial, new_serial, swapped_at);
  RETURN admin.change_meter(new_serial, swapped_at, was.endpoint_id, was.unit_id);
END
$$;

-- The registry is only added to, with this one exception: the meters
-- registered before the rule above whose serial no reading has carried were
-- never true, so they go, with their placements. One that a swap or a fill
-- request names stops the migration instead (a foreign key), to be looked at.
ALTER TABLE registry.meter_versions DISABLE TRIGGER refuse_change;
ALTER TABLE registry.meters DISABLE TRIGGER refuse_change;

DELETE FROM registry.meter_versions v
 WHERE NOT EXISTS (SELECT FROM store.readings r WHERE r.meter_serial = v.serial);
DELETE FROM registry.meters m
 WHERE NOT EXISTS (SELECT FROM store.readings r WHERE r.meter_serial = m.serial);

ALTER TABLE registry.meter_versions ENABLE TRIGGER refuse_change;
ALTER TABLE registry.meters ENABLE TRIGGER refuse_change;

-- migrate:down
-- Forward only. Undo with a new migration.
