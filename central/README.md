# central

The central store, `minnalavu` in the names table: PostgreSQL with
TimescaleDB, and PostgREST in front of it as the only thing collectors talk to.
In phase 1 it is configuration, not an application: the schema, the ingest
function and the role grants are the code, as SQL migrations with SQL tests.

The directory is not named `minnalavu/`, since that is the repo itself.

## Layout

- `migrations/`: plain SQL, applied in order by [dbmate](https://github.com/amacneil/dbmate)
  (one static binary; it records applied versions in `public.schema_migrations`).
  Forward only: a rollback would drop raw data, so a mistake is undone by a new
  migration. Never edit one that has been applied anywhere that matters.
  `0050_baseline.sql` is the schema the first 50 migrations left, in one file
  with a comment on every object; a store already at 0050 has nothing
  pending, and the old files are in git history.
- `test/*.sql`: the SQL tests, each a transaction that is rolled back; helpers in
  `test/lib/assert.sql`.
- `bin/`: `migrate`, `load-profiles`, `test`, `check-sql`, `dev-db` (dev only),
  `collector-token`, `alert` and `test-alert`.

## Schemas and roles

- `store`: the data. `readings` and `missed_reads` are hypertables. A reading
  is keyed on `(meter_serial, register_key, read_at)`, the serial being the one
  the meter reported, and carries the product code it reported too, its value
  as sent, and the profile version it was decoded under; no raw words, unit or
  kind (the profile catalog, below, gives those). A missed
  read is a fact about an address, keyed on `(collector_id, endpoint_host,
  endpoint_port, unit_id, register_key, read_at)`, and carries the serial read
  in its round, or none, its profile version, and any raw words no value came
  of. `firmware_reads`: a meter's software and firmware
  names as read, with the serial and product code read with them, keyed on
  `(collector_id, endpoint_host, endpoint_port, unit_id, read_at)`, a name it
  did not give NULL; a collector sends one when something in it changed, and
  the first after it starts, so the latest record holds until the next.
  `probe_reads`: each identity read of a probe of a unit with no profile,
  per profile the probe tried, as it came: its words, or its failure
  (reason, exception code, detail); keyed on `(collector_id, endpoint_host,
  endpoint_port, unit_id, probed_at, profile, identity_check)`. Its table,
  address and count are its profile version's `profile_identity`.
  `clock_checks`: each SNTP query a collector made of its clock, keyed on
  `(collector_id, t1)`, with its trigger, server and outcome; the collector's
  `t1` and `t4` as `timestamptz` (microseconds), and, when it was answered, the
  server's `t2_unix` and `t3_unix` as Unix time in `numeric` seconds (exact to
  the nanosecond, which `timestamptz` cannot hold), the address, stratum, leap
  indicator and reference id; a kiss-o'-death keeps its address and reference id
  (the kiss code). The views on it are under *Clock checks* below.
  `latency_days`: each meter's request latency for a UTC day as one poller
  counted it, keyed on `(collector_id, endpoint_host, endpoint_port, unit_id,
  day, poller_started_at)`, so a restart's part of a day is a row of its own:
  the bucket version, retries, timeouts, the exact `max_ms` (NULL when nothing
  answered) and `buckets`, every bucket's count, and the late replies:
  `late_data` and `late_exceptions` (by code, `{"11": 2}`), both NULL for an
  entry from a collector that does not count them; and `crc_trimmed`, the
  replies taken without the RTU CRC their gateway appended, NULL likewise.
  The views on it are under *Request latency* below.
  `stored_entries` (a hypertable on `meter_time`): each quantity of each
  history, snapshot and load-survey entry a collector copied from a meter,
  keyed on `(meter_serial, store, register_key, meter_time)`, the meter's own
  stamp as a `timestamp` with no zone (a load-survey entry's is its
  interval's start, and only it has `interval_s`), never the slot it was read
  at. It carries its value as sent, the profile version it was decoded under
  (a foreign key to that version's stored quantity, so its unit and kind are
  the catalog's), the product code, the slot, `copied_at` (the collector's
  clock), any request id as first sent, and where it was copied from; no raw
  words, unit or kind. An entry copied again that says the same (value,
  interval, profile version, product code) is a duplicate, whatever its slot,
  copy time or address; one that says otherwise goes to
  `stored_entry_conflicts`, beside the stored one, which stands.
  `meter_clock_reads`: a meter's clock as read beside the collector's, raw,
  keyed on `(collector_id, endpoint_host, endpoint_port, unit_id,
  collector_at)`, with the serial, profile version and `meter_time` (no
  zone); a read that differs from the stored one under its key goes to
  `meter_clock_read_conflicts`, beside the stored one, which stands. Offsets
  against true time are for views, through the clock checks.
  `clock_writes`: each write to a meter's clock, keyed on `(collector_id,
  endpoint_host, endpoint_port, unit_id, sent_at)`, with the serial, `kind`,
  the time as `written` (an Elite 440's local time, an Elite 500's UTC), why
  the meter did not confirm it (`reason` NULL when it did), and
  `read_before_at` and `read_after_at`, foreign keys to the meter-clock reads
  either side of it. No view reads it yet.
  `utc_offset_reads`: each read of the UTC offset an Elite 500 is set to,
  keyed on `(collector_id, endpoint_host, endpoint_port, unit_id, read_at)`,
  with the serial and `utc_offset_s`, or `reason` where it was not read. No
  view reads it yet; the 500s not known to be at +05:30:
  `SELECT DISTINCT ON (meter_serial) * FROM store.utc_offset_reads ORDER BY
  meter_serial, utc_offset_s IS NULL, read_at DESC`, then the rows without 19800.
  `batches` (one row per batch, as first received), `uploads` (every arrival of a batch, with the collector's
  backlog), `reading_conflicts` (a reading whose key was already taken by one
  with other content) and `collectors`. Nothing in `store` can be updated,
  deleted or truncated, by any role (triggers).
- `api`: what PostgREST exposes. Two functions: `api.ingest(jsonb)`, `POST
  /rpc/ingest` with a batch (`contract/schema/batch.v1.schema.json`) as the
  body; and `api.collector_config()`, `GET /rpc/collector_config`, the calling
  collector's polling config (below).
- `admin`: operator functions, run as the database owner.
- `registry`: the device registry (below).
- `health`: views of collection health, read by the role `monitor`.
- `meter_stores`: the meters' own stores as an interface for readers, read
  by `monitor` (below).
- `jobs`: requests for reads on demand, the only thing the role
  `minkanakku_staff` may touch (below).

Roles: PostgREST logs in as `authenticator` (no privileges of its own) and
switches to the role the request's token names. Each collector has a role,
`collector_<id>`, which inherits from `collector` the right to execute
`api.ingest` and `api.collector_config` and nothing else. Both identify the
caller by that role, never by anything it sends.

## The profile catalog

`store.latency_bucket_versions`: each version of `contract/latency/`'s
bucket bounds, loaded with the profiles and never changed in the same way.

`store.profile_versions` and `store.profile_registers`: each version of each
profile in `contract/profiles/`, and per register its table, address, type,
word order and decimals (the decode; a float has no decimals), unit and kind.
Every reading and missed read names a profile version and a register of it
(a foreign key), so its unit and kind are the catalog's, and a value's
raw words are recoverable from the value and the decode. Nothing in the
catalog is ever updated or deleted (triggers refuse it, even for the owner).

`store.profile_stored`: per version, each stored quantity of its `stored`
section by store and register key, with its table, address (history and
snapshot) or parameter number (load survey), decode, unit and kind. It
refuses a `cumulative` quantity in the load survey and an `interval` one in
any other store: only a cumulative quantity is ever differenced as energy.
Every stored entry names one of these rows, so a cumulative quantity can
never be recorded as a load-survey entry, nor an interval one in a history
or snapshot.

Load it as the owner after migrating, and again whenever a profile gains a
version:

    bin/load-profiles 'postgres://owner@host:5432/minnalavu?sslmode=require'           # what it would load
    bin/load-profiles 'postgres://owner@host:5432/minnalavu?sslmode=require' --apply

Every file, profiles and bucket versions, is loaded in one transaction. A
bucket version already loaded is left as it is when its bounds are the same,
and refused otherwise. A profile version already loaded is left as
it is when its file still names the same registers and stored quantities
with the same decode, address or parameter, unit and kind (a change to
`verified_on_device` or a source is no change), and refused otherwise,
loading nothing: a loaded version never changes, so a correction is a new
version.

## Request latency

Views over `store.latency_days`, as the owner. Percentiles are read as the
collector's status page reads them: nearest rank, the upper bound of the
smallest bucket holding at least p % of the answers, never above the exact
max (the max itself above the last bound), NULL when nothing answered.
Buckets merge only within a bucket version, so each figure names one.

- `store.latency_meter_days`: per meter (collector, host, port, unit), UTC day
  and bucket version, its entries merged: answered (the buckets' sum),
  retries, timeouts, p50, p90, p99 and max, in ms.
- `store.latency_endpoint_days`: the same per endpoint, every meter's entries
  merged, with how many meters.

## Clock checks

Views over `store.clock_checks` and `store.uploads`, as the owner (no other
role may read them). Figures are exact `numeric` seconds; an offset is what to
add to the collector's clock to get the reference's.

- `store.clock_offsets`: per answered check, the offset
  ((t2 − t1) + (t3 − t4)) / 2, the delay (t4 − t1) − (t3 − t2) and the error
  bound delay / 2, with t2 and t3 shown as `timestamptz` too (cut to
  microseconds) and the reference id decoded.
- `store.upload_clock_offsets`: per upload, the fallback when NTP does not
  answer: `received_at − sent_at`, a one-sided bound. The true offset is this
  less the unknown transit time, so at most this; it is never an NTP-grade
  offset.
- `store.clock_check_references`: each reference id decoded: a kiss code
  (`RATE`, `DENY`) or a stratum 1 source (`GPS`) as text, any other stratum's
  as a dotted quad.
- `store.ungrounded_readings`: readings with no answered check by their
  collector within 48 hours before or after them, by the collector's clock,
  with the nearest answered checks either side. Nothing is refused for it, and
  readings carry no such column.
- `store.energy_drops`: per cumulative reading lower than the one before it
  of the same serial and register by `read_at` (a reset, a swap, a write, or
  the clock stepping back), both readings with their batch's clock claim
  (`clock_source`, `clock_last_sync_at`) and whether an answered check grounds
  each. Compared exactly, Wh against kWh. `suspect` where neither reading is
  grounded: the drop may be the clock, not the meter.

## The device registry

Which endpoints, polling targets and meters exist, where each sits and how it
is polled, from when, in the shape of the collector's polling config
(`contract/config/config.v1.schema.json`), so that config can later be served
from here. `test/config.sql` holds the registry's checks to that schema and to
`contract/fixtures/config.v1.cases.json`: the same ranges, framings, host,
profile name and serial rules.
Collectors are `store.collectors`.

- `registry.endpoints`, `registry.targets` and `registry.meters` hold
  identities only: an endpoint by an operator-chosen id (so it survives a new
  address or a move to another collector), a target by its endpoint and unit
  id (a place to poll, whatever meter answers there, so a unit is polled
  before its serial is known), a meter by its serial (as readings carry it).
- `registry.endpoint_versions`, `registry.target_versions` and
  `registry.meter_versions` hold their state: a target's profile, interval
  and retry interval (NULL: its endpoint's), and the target a meter is placed
  at; each value stored once. An interval, an endpoint's or a target's,
  divides a day (86,400,000 ms), since rounds fall on slots from the
  collector's local midnight; a retry interval need not.
  Each row is the whole state from `valid_from` until the next row's: a move,
  a new interval, a retirement or a swap adds a row. Nothing in `registry` is
  ever updated or deleted (triggers refuse it, even for the owner). A mistake
  is corrected by a row with the same `valid_from`; the one recorded last
  holds, and the mistaken row is kept. The one exception was a migration
  of 2026-12-01 (now in the baseline's history), which deleted the meters
  registered before the rule below whose serial no reading had carried.
- A serial is registered only once a reading has carried it:
  `admin.register_meter`, and `admin.swap_meter` for the new meter, refuse
  one that none has (SQLSTATE 23503). A target is polled without a meter;
  its readings name the serial, and `health.unregistered_serials` lists it
  until it is registered.
- `registry.endpoint_history`, `registry.target_history` and
  `registry.meter_history` give the state that
  holds over each period `[valid_from, valid_to)`; `valid_to` is NULL while
  open.
- `registry.meter_swaps`: a meter replaced by another in the same place.

After every change, the whole history is checked, so a back-dated change is
judged against what came after it too: an endpoint's host and port appear once
per collector, one meter in service at a target at a time, a target in
service only while its endpoint is, and a meter only while its target is. A
change that breaks one is refused (SQLSTATE 23P01).

Admin functions, as the owner, with named arguments; each takes the time it
holds from, which may be in the past:

    SELECT admin.register_endpoint(endpoint_id => 'site_a_chain_1', valid_from => '2026-11-01T00:00Z',
      collector_id => 'pilot_01', host => '10.0.0.21', port => 502, framing => 'tcp',
      polled_by_other_system => false, timeout_ms => 1000, max_timeouts => 3, retries => 2,
      busy_backoff_ms => 500, reconnect_backoff_min_ms => 1000,
      reconnect_backoff_max_ms => 60000, interval_ms => 900000,
      retry_ms => 1800000);   -- copies nothing
    SELECT admin.register_target(endpoint_id => 'site_a_chain_1', unit_id => 1,
      valid_from => '…', profile => 'elite_440', interval_ms => NULL,
      retry_ms => NULL);   -- NULL: the endpoint's
    SELECT admin.register_meter(serial => '…', valid_from => '…', endpoint_id => 'site_a_chain_1',
      unit_id => 1);

- `admin.change_endpoint(…)`, `admin.change_target(…)`, `admin.change_meter(…)`:
  the same arguments as register; the whole new state (readdress, move,
  reprofile, retime, correct). An endpoint copies its meters' stored entries
  only when `copy => true`: `register_endpoint` takes it optionally, off when
  left out, and `change_endpoint` requires it, so a change cannot switch
  copying off unseen. `retry_ms`, how soon a meter that gave no reading in a
  round is read again (until it has been silent at two of its slots in a row,
  then at its slots only), has no default in any of the four that set an
  interval: register and change, endpoint and target. `trailing_crc` marks
  a gateway that appends the reply's RTU CRC inside a Modbus TCP frame
  (framing `tcp` only), so the collector takes such a reply without it;
  optional in register, off when left out, and required in change.
  `adjust_clocks` has the collector step its meters' clocks to NTP time, at
  most 120 s a day each; optional and required in the same way, and refused
  on an endpoint another system polls.
- `admin.set_copy_window(collector_id, valid_from, start_time, end_time)`:
  the window of the collector's local wall clock that copies run in, in
  whole minutes, from `valid_from`; an end before the start crosses
  midnight. A collector with no window in force is served a config without
  one, which it refuses.
- `admin.retire_endpoint(endpoint_id, valid_from)` (its targets must be
  retired first), `admin.retire_target(endpoint_id, unit_id, valid_from)` (its
  meter must be moved or retired first), `admin.retire_meter(serial, valid_from)`.
- `admin.swap_meter(old_serial, new_serial, swapped_at)`: the old meter
  retires and the new one takes its target; a new meter of another model is
  `admin.change_target` from the same time.
- A target registered with `profile => NULL` is not identified: its
  collector probes it daily (the endpoint's `probe` in the polling config)
  and reads none of its registers. `health.target_identities` and
  `health.probed_targets` say what its latest probe found.
  `admin.profile_target_from_probe(endpoint_id, unit_id)` sets the one
  profile that accepts the product code that probe read, from the probe's
  time, keeping the target's intervals; refused unless exactly one does.

Hierarchy edges and meter-to-account assignments are not kept here. They
belong to `minkanakku`, which maps meters to accounts and refers to meters by
serial.

## Health views and the monitor role

Read over an SSH tunnel; nothing is exposed. All of them are as of `now()`.

- `health.collectors`: per collector, last upload and last reading, clock
  source and last sync (of the batch first received last), the backlog of its
  latest upload (events, bytes, batches, oldest, capacity, share used,
  refused, discarded files, quarantined), and missed reads within the lookback,
  by reason. A collector is judged only while it has an endpoint in service.
- `health.meters`: per registered meter, where it is, its target's profile and
  expected interval,
  last reading, missed reads within the lookback by reason, and whether it is
  silent. A meter is expected to be read while it and its endpoint are in
  service and no other system polls the endpoint. A missed read counts for
  the meter whose serial it carries or, with none, for the meter registered at
  its address now.
- `health.meter_rounds`: per meter expected to be read, the rounds due since
  the lookback or its coming into service (whole intervals, at its interval
  now) and the rounds it was read in since then, wherever it was read. A
  round is its readings run together: one more than half an interval after
  the last starts the next. Rounds not uploaded yet count as not read. No
  problem kind is raised on it.
- `health.targets`: per registered target, as registered now: its profile,
  the meter placed there now (if any), its expected interval, the last
  reading and the last missed read at its unit whatever serial they carry, at
  each address its endpoint had while in service, and whether it is silent.
  A target is expected to be read while it and its endpoint are in service,
  no other system polls the endpoint, and it has a profile; with no profile
  it is `probed` instead.
- `health.target_identities`: per probed target and profile its latest probe
  tried: the product code and serial read, as text the way the collector
  reads it, whether that profile accepts the code, whether the unit
  answered, and each read as it came. `health.probed_targets`: per probed
  target, its latest probe's verdict (`identified`, `unsupported`,
  `unidentified`, `unanswered`, or NULL before the first) and a detail.
- `health.endpoints`: per registered endpoint, as registered now, the reads
  due at it within the lookback (one per register: a reading or a missed
  read), counted at each address it had while in service and by its
  collector; missed reads by reason; `failed_reads`, the missed reads other
  than `decode` and `profile_mismatch` (the meter answered); `error_rate`,
  failed over due, NULL when none was due; and `erroring`, at or above
  `endpoint_error_rate` while in service and not polled by another system.
  Counted on an address and time index, so a run costs the lookback's
  readings, never a scan of all of them. Request latency is in
  `health.endpoint_latency`.
- `health.endpoint_days`: the same counts per registered endpoint per UTC
  day of the last 14, today's part included, from the day it was
  registered, whatever the lookback; with the units due that day (in
  service, with a profile, the endpoint in service and not polled by
  another system) and the units with a reading, and whether the endpoint
  was in service, and polled by another system, for any part of the day.
  Facts only, with no threshold and no problem kind: `minkanakku` judges
  which endpoints never answered or stopped.
- `health.endpoint_reach`: per endpoint silent or erroring, whether it is
  silent, erroring (and not silent), closing connections, and unreachable
  (below), with what each is judged by: one definition, which
  `health.problems` and `health.copy_meters` read.
- `health.endpoint_latency`: per registered endpoint, as registered now, a
  row per UTC day overlapping the lookback and bucket version, from
  `store.latency_endpoint_days` at each address it had while in service that
  day: meters, entries, answered, retries, timeouts, p50, p90, p99 and max.
  Only the lookback's days are read (by index on the day). No problem kind
  is raised on it.
- `health.endpoint_timeouts`: the same rows with the endpoint's `timeout_ms`
  now and its meters' late replies: `late_entries` of the entries counted
  them, and `late_data` and `late_exceptions` summed over those (NULL when
  none did). A late data reply is the sign to raise the timeout; a late
  exception 11, that a dead meter costs retries. No problem kind is raised
  on it.
- `health.unregistered_serials`: serials with readings within the lookback
  that are not in the registry.
- `health.unregistered_serial_places`: the same serials, one row per place
  (collector, host, port, unit) each was read at within the lookback.
- `health.place_serials`: places (collector, host, port, unit) whose readings
  and missed reads within the lookback carry more than one serial, registered
  or not; one row per place and serial, with its readings, its missed reads
  and when it was first and last seen there.
- `health.misplaced_serials`: registered serials read within the lookback at
  a place (collector, host, port, unit) other than where the registry put them
  when each reading was taken; one row per serial and place.
- `health.meter_firmware`: per serial, the latest names it reported, when
  they were first read and arrived (a resend after a restart does not move
  that), the latest earlier record whose names differ, and whether there is one.
- `health.collector_clocks`: per collector, its last clock check (by its own
  clock) and outcome, the server's time, offset and error bound of its last
  answered one, the offset bound of its latest upload, and whether it is
  unchecked: in service, not silent, and no answered check within 48 hours by
  the server's clock (counted from registration when it has none).
- `health.energy_drops`: the drops in `store.energy_drops` at or just after
  a reading whose batch arrived within the lookback, found by index from those
  batches, never by a scan of the readings.
- `health.copy_targets`: per registered target copied now (it and its
  endpoint in service, `copy` on, no other system polling it): since when its
  endpoint has copied without a break, the serial its last meter-clock read
  at the unit's address found (none until one comes), when that serial's
  clock was first read anywhere (when a collector able to copy first saw
  it), the meter's offset from UTC as that read measured it (zone and drift
  together), and the collector's last upload. Meter times below are placed
  beside the server's by that offset.
- `health.missed_snapshots`: per copied 440, each meter day whose snapshot
  (stamped at the meter's midnight, replaced at the next: a 440 keeps one)
  was not copied: taken after its endpoint began copying and the meter was
  first seen, replaced at least `snapshot_missed_margin` before the meter's
  clock at the collector's last upload, and replaced within the lookback.
  Each day is one lookup by serial, store and stamp range.
- `health.copy_stores`: per copied meter and each store its profile is judged
  on (440: history, load survey; 500: history, snapshot, load survey), the
  newest entry copied and whether the store is behind: no entry stamped later
  than its `*_behind_after` before the meter's clock at the collector's last
  upload, and copied and seen since before then. `behind` is one lookup by
  serial, store and stamp range; `newest_entry` one per register key.
- `health.meter_clock_offsets`: per meter-clock read, its collector's
  answered clock check nearest it within 48 hours, and the meter's offset
  from UTC that check gives (its zone and error together); no check within
  the bound, no offset.
- `health.meter_clock_steps`: per grounded meter-clock read whose batch
  arrived within the lookback, its step from the same serial's previous
  grounded read, when that passes `meter_clock_step_after`: the clock was
  set or stopped between the two.
- `health.meter_clocks`: per target in service, the last grounded
  meter-clock read at its address, its offset, and its distance from the
  median offset of its collector's meters (a collector's meters share a
  zone, so the zone cancels). Far past `meter_clock_far_after`, judged only
  where the collector has at least three such meters.
- `health.copy_meters`: per copied meter, the stores behind in
  `health.copy_stores`, the days missed in `health.missed_snapshots`, and its
  polling interval; polled slowly when its copies fail and it is polled less
  often than `copy_failing_interval`; and `endpoint_unreachable`, its
  endpoint unreachable in `health.endpoint_reach`, where the endpoint is what to fix.
- `health.problems`: one row per problem, `(kind, subject)` naming it and
  `detail` describing it now. Beside them, the key columns `collector_id`,
  `endpoint_id`, `host`, `port`, `unit_id` and `serial` say what the problem
  is about, for a reader to join on rather than parse `subject`: each is set
  where the problem is about that one thing and NULL where it spans several
  or none. A target's problem names the meter placed there; a problem about
  a place as read (`several_serials_at_place`, `firmware_changed`) has its
  host, port and unit but no `endpoint_id`; one gathered over a meter's
  readings from anywhere (`unregistered_serial`, `misplaced_serial`,
  `serial_at_several_places`, `energy_backwards`, `meter_clock_step`) has
  only its serial. What each kind means, and what an operator does about
  it, is in `health.problem_kinds`, below. For a developer, when each is
  raised, when it is not listed, and what its detail holds:
  - `collector_silent`: no upload for `collector_silent_after`.
  - `clock_unchecked`: unchecked in `health.collector_clocks`; detail: since
    when, and what the last check was.
  - `endpoint_silent`: every expected unit of the endpoint silent, as
    `target_silent` counts it; not listed when its collector is silent;
    detail: the units, the last reading at any, the last missed read, the
    address, and the copies failing behind it.
  - `target_silent`: no reading at the unit for `meter_silent_intervals` ×
    its interval, counted from when it came into service if later, whatever
    missed reads there were; not listed when its collector is silent or its
    endpoint unreachable; subject `<endpoint> unit <n>`; detail: the last missed read, the
    address, the profile and the meter placed.
  - `meter_silent`: no reading for `meter_silent_intervals` × its interval,
    counted from when it came into service if later; not listed when its
    collector or its target is silent, or its endpoint unreachable.
  - `endpoint_never_read`, `target_never_read`, `meter_never_read`: each in
    place of the `*_silent` above when its subject has had no reading since
    it last came into service. A probed target (no profile) is never
    `target_silent` and never makes its endpoint silent; it is
    `target_never_read` when nothing answered its latest probe (timeouts,
    unreachable, exceptions 0A and 0B), or when no probe has come a day
    after it came into service.
  - `target_identified`, `target_unsupported`, `target_unidentified`: a
    probed target's latest probe read a product code a profile accepts; a
    product code none accepts; or an answer with no product code. Not
    listed when its collector is silent or its endpoint unreachable; detail: per profile
    tried, the product code and serial read, or the reads as they came.
  - `endpoint_errors`: erroring in `health.endpoints`, and not silent;
    detail: the failed and due reads, the rate, the missed reads by reason,
    the address, and when it is unreachable, the copies failing behind it.
  - `endpoint_closes_connections`: in place of the endpoint's
    `endpoint_silent`, `endpoint_never_read` or `endpoint_errors` when its
    last missed read within the lookback was `unreachable` with detail
    `closed` and nothing at it has been read since; detail: that time, the
    last reading within the lookback, the address, the copies failing behind it.
  - An endpoint is *unreachable* (`health.endpoint_reach`) when it is
    silent, closes connections, or has at least `endpoint_unreachable_share` of
    its reads within the lookback missed as `unreachable`. Nothing at it but
    the endpoint is then listed for its silence or copies: its detail ends
    with how many of its meters have copies failing, and their snapshot days
    missed. Clock, firmware, serial and energy kinds are listed as ever.
  - `endpoint_trailing_crc`: an endpoint in service marked `trailing_crc`, a
    gateway to check at its panel; detail: since when, the last day since
    then the collector took a reply without its CRC there and how many, or
    else, from the first day its units answered with trims counted, that it
    took none (the mark may then be cleared), and the address.
  - `backlog_near_capacity`: bytes at or above `backlog_near_capacity` of the
    buffer. `backlog_refused`, `backlog_discarded`, `backlog_quarantined`:
    above zero in the latest upload; `refused` counts since the collector
    started, so it clears on a restart.
  - `config_refused`: the latest upload reports a served config the collector
    refused; detail: that digest, the reason, the digest it still applies.
  - `unregistered_serial`, `misplaced_serial`: one per serial; detail: every
    place it was read.
  - `serial_at_several_places`: an unregistered serial read at more than one
    place; detail: every place.
  - `several_serials_at_place`: a place whose readings carry more than one
    serial; detail: each serial's readings and times, so a handover shows
    apart from interleaving.
  - `firmware_changed`: a serial whose latest names differ from an earlier
    record, while the batch that first brought the latest names arrived
    within the lookback, so a weeks-late change is flagged when it arrives,
    and a resend neither hides nor renews it.
  - `energy_backwards`: a serial with a drop in `health.energy_drops`;
    detail: each drop, both readings' clock signals, whether it is suspect.
  - `snapshot_missed`: a serial in `health.missed_snapshots`; detail: its
    meter days, the meter's clock as last read, the address.
    `copy_behind`: a store behind in `health.copy_stores`; subject
    `<serial> <store>`; detail: its newest entry copied and the threshold.
    Both are measured at the collector's last upload, so a collector gone
    quiet shows as `collector_silent`, not as copies missed. Neither
    is listed when its endpoint is unreachable.
  - `meter_clock_step`: a serial in `health.meter_clock_steps`; detail: each
    step, the reads either side, the address. `meter_clock_far`: far in
    `health.meter_clocks`; detail: its offset, its distance from the median
    and of how many meters.
  - `copy_failing_polled_slowly`: polled slowly in `health.copy_meters`;
    detail: what fails, its interval, the threshold; not listed when its
    endpoint is unreachable.

  A kind added to the view needs a row in `health.problem_kinds`, and a test
  of its key columns through `pg_temp.keys` (`test/lib/problems.sql`), which
  checks the row.
- `health.problem_kinds`: one row per kind `health.problems` raises:
  `kind`; `level`, what its subject names (`collector`, `endpoint`, `target`,
  `meter` for a serial, `meter_store` for a serial and one of its stores,
  `place` for an address as read); `meaning`, one sentence for an operator;
  and `action`, what to do. Literal rows in a migration, so the words change
  only through the repo; readers show them rather than keep a copy.
- `health.stored_entries`, `health.stored_entry_conflicts`,
  `health.meter_clock_reads` and `health.meter_clock_read_conflicts`: every
  row of their `store` tables, the first and third with `received_at`, when
  the batch that brought it first arrived, so a late copy is found by
  arrival, as readings are.
- `health.thresholds`: the thresholds in force, from
  `registry.health_thresholds` (append-only; the last row set holds). Change
  them as the owner:

      SELECT admin.set_health_thresholds(collector_silent_after => '1 hour',
        meter_silent_intervals => 4, backlog_near_capacity => 0.8, lookback => '1 day',
        endpoint_error_rate => 0.05, snapshot_missed_margin => '1 hour',
        history_behind_after => '62 days', snapshot_behind_after_elite_500 => '14 days',
        load_survey_behind_after_elite_440 => '7 days', load_survey_behind_after_elite_500 => '30 days',
        meter_clock_step_after => '5 minutes', meter_clock_far_after => '15 minutes',
        copy_failing_interval => '30 minutes',
        endpoint_unreachable_share => 0.5);

  `endpoint_error_rate`'s first value, 0.05, is a guess until the pilot's
  figures say what a healthy chain misses.
  So are the first values of `snapshot_missed_margin` (1 hour),
  `history_behind_after` (62 days), `snapshot_behind_after_elite_500` (14
  days), `load_survey_behind_after_elite_440` (7 days) and
  `load_survey_behind_after_elite_500` (30 days), until the pilot's copies show
  what its meters keep: each sits below what the pilot's meters of that model
  held (a 440 34 days of load survey, a 500 52 snapshots and 332 days; six
  histories each). And of `meter_clock_step_after` (5 minutes, far above
  a meter's drift between reads), `meter_clock_far_after` (15 minutes) and
  `copy_failing_interval` (30 minutes, the 440's load-survey interval), and
  `endpoint_unreachable_share` (0.5: most of an endpoint's reads).

The role `monitor` may select from these views and those in
`meter_stores` (below), and nothing else: no raw
table, no registry table, nothing in `api` or `admin`, no function, no writes
(`test/grants.sql`). It cannot log in; a login is a member of it, one per
person or job:

    CREATE ROLE alert_job LOGIN PASSWORD '…' IN ROLE monitor;

## The meters' own stores, for readers

`meter_stores` is an interface: `minkanakku` reads it, so change it with the
same care as the collector contract. A row is keyed on `(meter_serial,
register_key, meter_time)` and never changes once shown, so a reader may
keep the key as a pointer and read through it later.

- `meter_stores.history`: every quantity of every history entry copied, as
  first stored: the key, `value` (unrounded, as sent), `unit`, `profile`,
  `profile_version`, `product_code`, `copied_at` and `collector_id`,
  `received_at` (when its batch first arrived, so a late copy is found by
  arrival), and `conflicts`, how many copies under the same key said
  otherwise. `meter_time` is the meter's own stamp, local, no zone, and not
  only a month's start: a meter closes a history entry at other times too.
  The value stands as first stored whatever `conflicts` says, which is not a
  verdict that it is the right one.
- `meter_stores.history_conflicts`: each of those copies, once per batch that
  brought it: the key, `value`, `unit`, the decode, the copy and its
  `received_at`.
- `meter_stores.load_survey` and `meter_stores.load_survey_conflicts`: the
  same for the load survey, with `interval_s` on every row, since the
  interval is set per meter and may change. `value` is the energy of one
  interval, never cumulative: summed it is for display, not billing.
  `meter_time` is the interval's start on the meter's own clock; its offset
  from UTC is in `health.meter_clock_offsets`, and where that offset jumped
  in `health.meter_clock_steps`. One meter's quantity over a span is found
  on the store's key.
- `meter_stores.max_demand` and `meter_stores.max_demand_conflicts`: the
  same for each quantity's maximum demand, a power in its profile version's
  unit (`kW`, `kVA`; `W`, `VA` on a 500), never energy. `meter_time` is the
  meter's own local time of that maximum, so a demand that rises within a
  month is a new row: a reader takes the latest per quantity in each billing
  period.

The evidence of each copy (slot, address, batch, request) stays in
`health.stored_entries`.

## The alert job

`bin/alert`, run by cron on the VPS: it reads `health.problems` as a member of
`monitor` and mails when they change. Bash, `psql` and `curl` (which speaks
SMTP), so nothing to install beyond what the VPS has for Postgres; it needs
bash 5 and, in the crontab line below, `flock` (util-linux).

- **Policy: one mail per change.** A mail goes out when a problem appears or
  clears, listing what is new, what cleared and what is still open; nothing
  is sent while the problems stay as last reported, and nothing when all is
  well. If the health views cannot be read (the database is down, the login
  fails), that is a problem too: mailed once, cleared when they can be read
  again, and every such run exits 1.
- **State: a local file** (`ALERT_STATE_FILE`, one `kind<TAB>subject` per line
  open as last reported), written only after a mail is sent, so a failed send
  is retried on the next run. Kept on the VPS rather than in the database so
  that `monitor` stays strictly read-only; losing it costs at most one repeat
  mail.
- **Config, all required** (the run stops with status 2, naming what is
  wrong, before reading or sending anything): `ALERT_DB_URL` (a connection
  string, so the database may be elsewhere; a password belongs in `~/.pgpass`
  rather than the URL), `ALERT_SMTP_URL` (`smtps://host:465` or
  `smtp://host:587`), `ALERT_SMTP_TLS` (`required`; `none` only for a local
  mail catcher), `ALERT_SMTP_USER`, `ALERT_SMTP_PASSWORD` (handed to curl on a
  pipe, not on its command line), `ALERT_FROM`, `ALERT_TO` (comma-separated)
  and `ALERT_STATE_FILE`.
- Without `--apply` it prints the mail it would send and keeps no state.

On the VPS, with the settings as `export ALERT_…=…` lines in
`/etc/minnalavu/alert.env` (mode 600, owned by the job's user), every five
minutes:

    */5 * * * * flock -n /run/lock/minnalavu-alert.lock sh -c '. /etc/minnalavu/alert.env && exec bash /opt/minnalavu/central/bin/alert --apply' >>/var/log/minnalavu/alert.log 2>&1

`flock -n` skips a run while the last one is still going, so two runs never
send the same mail.

## Reads on demand and the role minkanakku_staff

`minkanakku`'s staff side asks a collector to read meters now; the collector
learns of it from its next upload's answer (a doorbell on a message broker
will wake it sooner), runs it, and tags what it reads with the request's id.

- `jobs.requests` (with `jobs.request_meters`): one row per request, the
  collector, the kind (`read_on_demand` here; `fill_copies`, below), the meters by serial, an opaque
  `requester` reference `minkanakku` resolves (1 to 200 characters, no control
  characters; nothing about the person), `requested_at` and `expires_at`, an
  hour later.
- `jobs.request_readings` and `jobs.request_missed_reads` link a request to the
  readings and missed reads that came for it, by their keys. Raw readings carry
  no request: the link is a row of its own, so a stored reading is never
  touched, and a resend links nothing twice. Readings carrying an id that is
  not one of the sending collector's requests are stored as any other and
  linked to nothing.
- `jobs.request_status`: each request with its meters, how many readings and
  missed reads have come for it, when the first came (`answered_at`), and its
  `state` as of `now()`: `answered` once any reading or missed read has come
  (even after expiry); else `expired` once `expires_at` has passed; else
  `pending`. A request that is never answered stays `expired`, as a record.
- Nothing in `jobs` is ever updated or deleted (triggers refuse it, even for
  the owner).

The role `minkanakku_staff` may call one function and read one view, and
nothing else (`test/grants.sql`); no other role may call the function. It
cannot log in; a login is a member of it, as for `monitor`. One login may
hold both roles, and so reach what each grants; it may hold no other role,
own nothing, and be granted nothing by name.

Snapshots, the load survey, readings and the catalog are not yet in
`meter_stores` or any reader's interface; each is a widening of it.

    SELECT jobs.request_job(collector_id => 'pilot_01', kind => 'read_on_demand',
      meters => ARRAY['…'], requester => '…');          -- returns the request id

It inserts the request and touches nothing else. Each meter must be in
service now, on an endpoint in service now with that collector, which no
other system polls; anything else is refused with SQLSTATE 22023, naming what
is wrong.

When ingest commits a batch that links readings or missed reads to a
request, it sends `NOTIFY request_answered` with the payload
`{"request_id": …, "batch_id": …, "readings": n, "missed_reads": n}` (what this
batch newly linked); a resend that links nothing new sends nothing. Any role
may `LISTEN`, and any role with a connection may `NOTIFY` on that channel, so a
notice says only "look again": read `jobs.request_status`.

## Copy fills

A collector copies each meter's stored entries newer than its own
high-water mark, so entries the store lacks behind that mark (a buffer
segment lost after it was accepted, a store moved or restored) are found and
filled on request, as the operator.

    SELECT * FROM admin.copy_holes(since => '2026-10-01');   -- meter-clock time

lists, per meter copied now whose clock has been read and per store its
profile copies but `max_demand` (stamped by each maximum's own time, so a
day without one is no hole), each day (a month, for history) between the store's oldest
entry of the serial (or `since`, if later) and its newest that holds no entry,
with `gone` (a fill result showed the meter no longer held it) and
`pending_request` (a fill offered now that will copy it). A store with no
entry of the serial has no holes: `health.problems` shows it as
`copy_behind`. Judging which holes to fill is the operator's, and a session
does it with the `minnalavu-ops` skill (`skills/minnalavu-ops/copy-holes.md`).

    SELECT admin.request_fill(collector_id => 'pilot_01', meters => ARRAY['…'],
      stores => ARRAY['load_survey', 'history'], from_time => '2026-10-01',
      to_time => '2026-11-01', requester => 'operator', expires_after => '3 days');

asks the collector to copy what its meters hold of those stores in the
range (from, to excluded), in its copy window. Each meter must be copied by
that collector now, and `max_demand` is not a store a fill names (a collector
reads it whole at each copy visit); anything else is refused with SQLSTATE
22023. The
collector sends the entries with the request's id (linked in
`jobs.request_stored_entries`, an entry the store already held among them)
and one `fill_results` item per meter and store: what of the range the meter
no longer held (`gone_before`, kept in `jobs.request_fill_results`). The
ingest answer counts them (`fill_results`: received, inserted, duplicate,
unlinked), and a fill is offered until every meter and store has its result;
`jobs.request_status` then shows it `answered`.

To move a store, freeze the collector's uploads (it buffers, as offline),
back up, restore into the new store, point the collector at it, then make
one fill per collector for what its meters hold. Without the freeze, readings
the old store accepted after the backup are in neither store nor buffer. The
steps are the `minnalavu-ops` skill (`skills/minnalavu-ops/store-move.md`).

## The served polling config

`GET /rpc/collector_config` (or `POST` with `{}`), with a collector's token,
answers with that collector's polling config as of now, in
`contract/config/config.v1.schema.json`'s schema version 1: its copy window
in force, as `HH:MM`; its endpoints in service, ordered by host (by its
bytes) and port, `polled_by_other_system` and `copy` as registered (`adjust_clocks` only when on), each with its targets in service by unit id, each target's
profile, its interval only when it has its own, and the serial of the meter
placed there when there is one. It is served as the registry holds it, valid
or not: a collector with no copy window in force gets none, one with no
endpoint in service gets none, and an endpoint
with no target in service no meters, which the collector refuses. Nor is a
serial checked against its profile's serial registers here; that is the
collector's parser's. Any other role gets 403.

Every ingest answer carries `config_digest`, the digest of that document as
`contract/fixtures/config.v1.digests.json` defines it, so a collector learns
of a change from its next batch or heartbeat. The backlog's `config` (the
digest the collector applies, and one it refused with the reason) is kept
per upload in `store.uploads` and shown in `health.collectors`.

## Answers from `POST /rpc/ingest`

- 200: stored, or already stored (a resend). The body names the `batch_id` and
  counts readings `received`, `inserted`, `duplicate` and `conflicting`,
  missed reads `received`, `inserted` and `duplicate`, and firmware reads
  `received`, `inserted`, `duplicate` and `conflicting` (a conflicting one is
  counted, not kept), and clock checks, latency entries, stored entries,
  meter-clock reads, clock writes and UTC offset reads the same (a conflicting stored entry is kept in
  `store.stored_entry_conflicts`, a conflicting meter-clock read in
  `store.meter_clock_read_conflicts`), and `config_digest` (above). Stored
  entries and meter-clock reads are counted per upload in `store.uploads` too, as
  readings and missed reads are. `jobs`, when the collector has
  pending requests, lists them oldest first, each with its `request_id`, `kind`,
  `meters` (serials), `requested_at` and `expires_at`; a request is listed
  until a reading or missed read for it arrives or it expires, so a collector
  runs each id once.
  `unknown_requests`, when the batch carried request ids that are not the
  collector's requests, lists them. Both are left out when empty. A batch with
  no readings and no missed reads is a heartbeat: it is stored as an upload,
  and its answer lists the jobs as any other.
- 422 (`PT422`): the batch does not match the schema, a reading or missed
  read names a register its profile version does not, a stored entry a
  quantity its profile version does not hold in its store, a clock write a
  meter-clock read the batch does not hold, or a latency entry does
  not fit its bucket version or itself (a count per bucket, retries at most the
  answers, `max_ms` in the last bucket counted, a poller started before its
  date ended); the message names the field.
- 503 (`PT503`): a reading, missed read, stored entry or meter-clock read is
  under a profile version, or a
  latency entry under a bucket version, the store has not loaded. The collector keeps the batch and sends it again; load the
  version (`bin/load-profiles`) and it is accepted.
- 409 (`PT409`): the batch id was already sent by another collector.
- 400 (`PGRST102`): the body is not JSON.
- 401 / 403: no token, a bad or expired token, or a role that is not a
  registered collector.

## Running it

PostgREST does not serve HTTPS ("To keep the code small and focused we do not
implement HTTPS", PostgREST v16 docs), so in production a reverse proxy
terminates TLS in front of it; collectors refuse plain HTTP. PostgREST takes
the database as a connection string (`db-uri`), so the database may run on
another machine; Postgres itself is never exposed beyond PostgREST.

PostgREST settings: `db-uri` (as `authenticator`), `db-schemas = api`,
`jwt-secret`, no `db-anon-role` (anonymous requests are refused), and
`openapi-mode = disabled`.

Applying migrations, as the database owner (a superuser: the first one creates
the TimescaleDB extension and the roles):

    bin/migrate 'postgres://owner@host:5432/minnalavu?sslmode=require'           # what is pending
    bin/migrate 'postgres://owner@host:5432/minnalavu?sslmode=require' --apply

Once, after the first migration: `ALTER ROLE authenticator LOGIN PASSWORD '…'`,
with the password PostgREST's `db-uri` uses. Then load the profile catalog
(above).

A new collector, as the owner:

    SELECT admin.create_collector('pilot_01');   -- returns its role, collector_pilot_01

then its token, signed with PostgREST's `jwt-secret`, for the collector's
`ALAVI_SERVER_TOKEN`:

    JWT_SECRET=… bin/collector-token pilot_01 365    # or never

## Dev and tests

Through `bin/dev central …`, with `docker compose up -d timescale postgrest mailpit`:

    bin/dev central bin/test             # the SQL tests, on a fresh minnalavu_test database,
                                         # with contract/profiles loaded
    bin/dev central bin/test-alert       # bin/alert on a fresh minnalavu_alert_test database,
                                         # mailing the mailpit catcher (its mailbox is cleared)
    bin/dev central bin/dev-db --apply   # migrate the dev database PostgREST serves, and load
                                         # contract/profiles into it
