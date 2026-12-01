-- A reading carrying serial, so the registry will take it
-- (registry.require_read). Read in 2000, from a collector and address no test
-- uses, so no view judging a lookback, a place or a placement sees it.

CREATE FUNCTION pg_temp.reported(serial text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  id uuid := gen_random_uuid();
BEGIN
  INSERT INTO store.collectors (id) VALUES ('sqltest_seen') ON CONFLICT DO NOTHING;
  INSERT INTO store.batches VALUES (id, 'sqltest_seen', '2000-01-01Z', 'ntp', NULL, 1, 0);
  INSERT INTO store.readings VALUES (serial, 'active_energy_import', '2000-01-01Z', 1.0,
    'elite_440', '192.0.2.1', 502, 1, 'sqltest_seen', id, 'ELITE440-445', 2);
END
$$;
