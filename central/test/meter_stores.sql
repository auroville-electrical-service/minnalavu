-- meter_stores.history, meter_stores.load_survey and meter_stores.max_demand, with their conflicts:
-- every quantity of every entry of each store, under a key that never changes.

\ir lib/assert.sql
\set basic `cat ../contract/fixtures/batch.v1.basic.json`

BEGIN;

SELECT admin.create_collector('sqltest_ms');

CREATE FUNCTION pg_temp.renamed(batch jsonb, id text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_set(batch, '{batch_id}', to_jsonb(id))
$$;

-- The basic batch under this id with its entry at index i given this value.
CREATE FUNCTION pg_temp.revalued(basic jsonb, id text, i int, value text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT pg_temp.changed(pg_temp.renamed(basic, id),
    jsonb_build_object('path', jsonb_build_array('stored_entries', i, 'value'), 'value', value))
$$;

CREATE FUNCTION pg_temp.history_rows() RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('%s %s %s %s %s %s %s %s %s %s %s', meter_serial, register_key,
                           meter_time, value, unit, profile, profile_version, product_code,
                           copied_at, collector_id, conflicts), '; '
                    ORDER BY meter_serial, register_key, meter_time)
  FROM meter_stores.history
$$;

SELECT pg_temp.ingest_as('collector_sqltest_ms', :'basic');

SELECT pg_temp.is(
  pg_temp.history_rows(),
  'SIM-445-0001 active_energy_import 2026-11-01 00:00:00 1234.5 kWh elite_440 3 ELITE440-445 '
  || '2026-11-01 00:00:04+00 sqltest_ms 0',
  'a history entry is shown with its unit, its decode and its copy, and no snapshot or '
  || 'load-survey entry is'
);

SELECT pg_temp.is(
  (SELECT received_at = now() FROM meter_stores.history),
  true,
  'and with when its batch first arrived'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_ms',
  pg_temp.renamed(:'basic', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1')
);

SELECT pg_temp.is(
  (SELECT conflicts FROM meter_stores.history),
  0::bigint,
  'a recopy that says the same is no conflict'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_ms',
  pg_temp.revalued(:'basic', 'a2a2a2a2-a2a2-4a2a-8a2a-a2a2a2a2a2a2', 0, '1234.6')
);
SELECT pg_temp.ingest_as(
  'collector_sqltest_ms',
  pg_temp.revalued(:'basic', 'a3a3a3a3-a3a3-4a3a-8a3a-a3a3a3a3a3a3', 0, '1234.7')
);
SELECT pg_temp.ingest_as(
  'collector_sqltest_ms',
  pg_temp.revalued(:'basic', 'a4a4a4a4-a4a4-4a4a-8a4a-a4a4a4a4a4a4', 2, '1.5')
);

SELECT pg_temp.is(
  (SELECT format('%s %s', value, conflicts) FROM meter_stores.history),
  '1234.5 2',
  'each recopy that says otherwise is counted, and the value stands as first stored'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '%s %s %s %s %s %s %s %s %s %s', meter_serial, register_key,
      meter_time, value, unit, profile, profile_version, product_code,
      copied_at, collector_id
    ), '; ' ORDER BY value)
  FROM meter_stores.history_conflicts),
  'SIM-445-0001 active_energy_import 2026-11-01 00:00:00 1234.6 kWh elite_440 3 ELITE440-445 '
  || '2026-11-01 00:00:04+00 sqltest_ms; '
  || 'SIM-445-0001 active_energy_import 2026-11-01 00:00:00 1234.7 kWh elite_440 3 ELITE440-445 '
  || '2026-11-01 00:00:04+00 sqltest_ms',
  'each conflicting history copy is shown with its unit, and no snapshot conflict is'
);

SELECT pg_temp.is(
  (SELECT bool_and(received_at = now()) FROM meter_stores.history_conflicts),
  true,
  'each with when it arrived'
);

-- The load survey: the basic batch's one entry, then recopies of it.
CREATE FUNCTION pg_temp.load_survey_rows() RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('%s %s %s %s %s %s %s %s %s %s %s %s', meter_serial, register_key,
                           meter_time, interval_s, value, unit, profile, profile_version,
                           product_code, copied_at, collector_id, conflicts), '; '
                    ORDER BY meter_serial, register_key, meter_time)
  FROM meter_stores.load_survey
$$;

SELECT pg_temp.is(
  pg_temp.load_survey_rows(),
  'SIM-445-0001 active_energy_import 2026-10-31 23:30:00 1800 0.25 kWh elite_440 3 ELITE440-445 '
  || '2026-11-01 00:00:05+00 sqltest_ms 0',
  'a load-survey entry is shown with its interval, its unit, its decode and its copy, and no '
  || 'history or snapshot entry is'
);

SELECT pg_temp.is(
  (SELECT received_at = now() FROM meter_stores.load_survey),
  true,
  'and with when its batch first arrived'
);

SELECT pg_temp.ingest_as(
  'collector_sqltest_ms',
  pg_temp.revalued(:'basic', 'a5a5a5a5-a5a5-4a5a-8a5a-a5a5a5a5a5a5', 1, '0.26')
);

SELECT pg_temp.is(
  (SELECT format('%s %s', value, conflicts) FROM meter_stores.load_survey),
  '0.25 1',
  'a load-survey recopy that says otherwise is counted, and the value stands as first stored'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(format(
      '%s %s %s %s %s %s %s %s %s %s %s', meter_serial, register_key,
      meter_time, interval_s, value, unit, profile, profile_version,
      product_code, copied_at, collector_id
    ), '; ')
  FROM meter_stores.load_survey_conflicts),
  'SIM-445-0001 active_energy_import 2026-10-31 23:30:00 1800 0.26 kWh elite_440 3 ELITE440-445 '
  || '2026-11-01 00:00:05+00 sqltest_ms',
  'each conflicting load-survey copy is shown with its interval and unit, and no history or '
  || 'snapshot conflict is'
);

SELECT pg_temp.is(
  (SELECT bool_and(received_at = now()) FROM meter_stores.load_survey_conflicts),
  true,
  'each with when it arrived'
);

-- Every history quantity of each profile, one entry each.
SELECT admin.create_collector('sqltest_ms_all');
INSERT INTO store.batches VALUES (
  'b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0', 'sqltest_ms_all',
  now(), 'ntp', null, 0, 0
);
INSERT INTO store.stored_entries
(
  meter_serial, store, register_key, meter_time, value, interval_s, profile, profile_version,
  product_code, slot, copied_at, endpoint_host, endpoint_port, unit_id, collector_id, batch_id
)
SELECT
  'ALL-' || q.profile, q.store, q.register_key, '2026-10-01T00:00:00', 1,
  CASE WHEN q.store = 'load_survey' THEN 1800 END, q.profile,
  q.version, 'any', 1, now(), '10.0.0.70', 502, 1, 'sqltest_ms_all',
  'b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0'
FROM store.profile_stored q
WHERE q.version = (
  SELECT max(v.version) FROM store.profile_versions v
  WHERE v.profile = q.profile
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', register_key, unit), ', ' ORDER BY register_key)
    FROM meter_stores.history
    WHERE meter_serial = 'ALL-elite_440'
  ),
  'active_energy_export kWh, active_energy_import kWh, apparent_energy_export kVAh, '
  || 'apparent_energy_import kVAh, reactive_energy_export kvarh, '
  || 'reactive_energy_export_while_active_export kvarh, '
  || 'reactive_energy_export_while_active_import kvarh, reactive_energy_import kvarh, '
  || 'reactive_energy_import_while_active_export kvarh, '
  || 'reactive_energy_import_while_active_import kvarh',
  'every history quantity of elite_440 is shown, once'
);

SELECT pg_temp.is(
  (
    SELECT string_agg(format('%s %s', register_key, unit), ', ' ORDER BY register_key)
    FROM meter_stores.history
    WHERE meter_serial = 'ALL-elite_500'
  ),
  'active_energy_export kWh, active_energy_export_l1 kWh, active_energy_export_l2 kWh, '
  || 'active_energy_export_l3 kWh, active_energy_forwarded kWh, active_energy_import kWh, '
  || 'active_energy_import_l1 kWh, active_energy_import_l2 kWh, active_energy_import_l3 kWh, '
  || 'apparent_energy_export kVAh, apparent_energy_forwarded kVAh, apparent_energy_import kVAh, '
  || 'reactive_energy_export kvarh, reactive_energy_import kvarh, reactive_energy_lag kvarh, '
  || 'reactive_energy_lead kvarh',
  'every history quantity of elite_500 is shown, once'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(
      format('%s %s %s', meter_serial, register_key, unit), ', '
      ORDER BY meter_serial, register_key
    )
  FROM meter_stores.load_survey
  WHERE meter_serial LIKE 'ALL-%'),
  (
    SELECT
      string_agg(
        format('ALL-%s %s %s', profile, register_key, unit), ', '
        ORDER BY 'ALL-' || profile, register_key
      )
    FROM store.profile_stored
    WHERE
      version
      = (
        SELECT max(v.version) FROM store.profile_versions v
        WHERE v.profile = profile_stored.profile
      )
      AND store = 'load_survey'
  ),
  'every load-survey quantity of each profile is shown, once'
);

SELECT pg_temp.is(
  (SELECT
    string_agg(
      format('%s %s %s', meter_serial, register_key, unit), ', '
      ORDER BY meter_serial, register_key
    )
  FROM meter_stores.max_demand
  WHERE meter_serial LIKE 'ALL-%'),
  'ALL-elite_440 active_demand_export kW, ALL-elite_440 active_demand_import kW, '
  || 'ALL-elite_440 apparent_demand_export kVA, ALL-elite_440 apparent_demand_import kVA, '
  || 'ALL-elite_500 active_demand_export kW, ALL-elite_500 active_demand_import kW, '
  || 'ALL-elite_500 apparent_demand_export kVA, ALL-elite_500 apparent_demand_import kVA',
  'every maximum demand of each profile is shown, once, in its own power unit'
);

SELECT pg_temp.is(
  pg_temp.unkeyed_scans(
    $$SELECT * FROM meter_stores.history WHERE meter_serial = 'SIM-445-0001'$$
  ),
  null,
  'a meter''s history is found on an index, never by a scan of the entries'
);

SELECT pg_temp.is(
  pg_temp.unkeyed_scans(
    $$SELECT * FROM meter_stores.load_survey
      WHERE meter_serial = 'SIM-445-0001' AND register_key = 'active_energy_import'
        AND meter_time >= '2026-10-01' AND meter_time < '2026-11-01'$$
  ),
  null,
  'a meter''s month of one load-survey quantity is found on an index, never by a scan of the '
  || 'entries'
);

SELECT pg_temp.is(
  pg_temp.unkeyed_scans(
    $$SELECT * FROM meter_stores.max_demand
      WHERE meter_serial = 'SIM-445-0001' AND register_key = 'active_demand_import'
        AND meter_time >= '2026-10-01' AND meter_time < '2026-11-01'$$
  ),
  null,
  'a meter''s maximum demands in a billing period are found on an index, never by a scan of '
  || 'the entries'
);

ROLLBACK;
