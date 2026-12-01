-- migrate:up

-- Every quantity of every load-survey entry copied, as first stored, keyed
-- as meter_stores.history is. value is the energy of one interval, not a
-- cumulative register: summed it is display, never a billed quantity, which
-- comes from cumulative registers only. interval_s is the length of that
-- interval, per row, since it is set per meter and may change: the meter's
-- interval setting as read when the entry was copied. meter_time is the
-- interval's start on the meter's own clock, local, no zone. To place it in
-- UTC, take the meter's offset from health.meter_clock_offsets at a read
-- near it; health.meter_clock_steps lists where that offset jumped, between
-- which the entries are on a clock that was set or stopped. conflicts
-- counts the copies under the same key that said otherwise
-- (meter_stores.load_survey_conflicts). A meter's entries are found on the
-- store's key (meter_serial, store, register_key, meter_time).
-- contract: central/test/meter_stores.sql, central/test/grants.sql
CREATE VIEW meter_stores.load_survey AS
  SELECT s.meter_serial, s.register_key, s.meter_time, s.interval_s, s.value, q.unit, s.profile,
         s.profile_version, s.product_code, s.copied_at, s.collector_id, b.received_at,
         coalesce(k.conflicts, 0) AS conflicts
  FROM store.stored_entries s
  JOIN store.profile_stored q
    ON (q.profile, q.version, q.store, q.register_key)
       = (s.profile, s.profile_version, s.store, s.register_key)
  JOIN store.batches b ON b.batch_id = s.batch_id
  LEFT JOIN (
    SELECT meter_serial, register_key, meter_time, count(*) AS conflicts
    FROM store.stored_entry_conflicts
    WHERE store = 'load_survey'
    GROUP BY meter_serial, register_key, meter_time
  ) k ON (k.meter_serial, k.register_key, k.meter_time)
         = (s.meter_serial, s.register_key, s.meter_time)
  WHERE s.store = 'load_survey';

GRANT SELECT ON TABLE meter_stores.load_survey TO monitor;

-- Each copy of a load-survey entry that said otherwise than the one stored
-- under its key, once per batch that brought it.
CREATE VIEW meter_stores.load_survey_conflicts AS
  SELECT c.meter_serial, c.register_key, c.meter_time, c.interval_s, c.value, q.unit, c.profile,
         c.profile_version, c.product_code, c.copied_at, c.collector_id, c.received_at
  FROM store.stored_entry_conflicts c
  JOIN store.profile_stored q
    ON (q.profile, q.version, q.store, q.register_key)
       = (c.profile, c.profile_version, c.store, c.register_key)
  WHERE c.store = 'load_survey';

GRANT SELECT ON TABLE meter_stores.load_survey_conflicts TO monitor;

-- migrate:down
-- Forward only. Undo with a new migration.
