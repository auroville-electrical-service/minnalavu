# Minnalavu

Open-source meter reading for Auroville Electrical Service (AVES). On-site
collectors poll ~500 (soon ~1,500) Secure Elite meters over read-only Modbus on
RS-485 daisy chains, buffer readings for weeks if offline, and forward them to a
central TimescaleDB store. Minnalavu measures and stops there: what each meter
read, when, and from which collector. Accounts, the meter hierarchy, tariffs,
rating, statements, the Tally export and the user portal belong to a separate
project, `minkanakku`, which reads the store through a read-only role and never
writes to it.

| Name | Tamil | Meaning | Role |
|---|---|---|---|
| `minnalavu` | மின்னளவு | electricity measure | The project and the central store |
| `alavi` | அளவி | meter / measurer | On-site collector |
| `minkanakku` | மின்கணக்கு | electricity account | Separate project: accounts, rating and billing |

## Layout

Sibling Mix projects (poncho, no umbrella), the central store, and the shared contract:

- `alavi/`: collector, a plain OTP app that must also run on Windows:
  no NIFs, nothing Linux-only. Nerves firmware, later, is a separate `alavi_firmware/`.
- `central/`: the central store (`minnalavu`): SQL migrations for PostgreSQL +
  TimescaleDB, behind PostgREST; SQL tests, above all of the grants.
- `kai_alavi/`: the handheld collector's TypeScript library (bun, Biome,
  `tsc`): no I/O; read requests and replies, the identity check, decode and
  batches, to the same contract fixtures as `alavi`.
- `contract/`: batch schema, meter register profiles, shared fixtures.
- `simulator/`: Modbus endpoint simulator with faults; a test dependency of `alavi`.
- `skills/`: operator procedures for sessions.

## Commands

Everything runs in the dev container (OrbStack): `bin/dev <project> <cmd>`.

```sh
bin/dev alavi mix test                 # or simulator
bin/dev alavi mix check                # format, warnings, credo --strict, dialyzer, test
bin/dev simulator mix check
bin/dev kai_alavi bun install          # once, and after a dependency change
bin/dev kai_alavi bun run check        # Biome, tsc, tests
bin/dev contract bin/check             # each tools/ script gives its fixture
bin/dev simulator mix simulator.run --port 5020 --framing tcp --meter 1:elite_440 --meter 3:elite_500

docker compose up -d timescale postgrest mailpit   # the central store, for those below
bin/dev central bin/test               # SQL tests, on a fresh test database
bin/dev central bin/check-sql          # SQL formatted (sqruff), migrations linted (squawk); --apply formats
bin/dev central bin/test-alert         # the alert job, against the mailpit mail catcher
bin/dev central bin/dev-db --apply     # migrate the dev database PostgREST serves
docker compose up -d postgrest_e2e     # the end-to-end test's own store, then:
bin/dev central bin/e2e-db             # recreate its database, and:
bin/dev alavi mix test --only e2e      # simulator -> collector -> PostgREST -> database
bin/dev . shellcheck bin/dev central/bin/* contract/bin/*   # shell scripts; and:
bin/dev . shfmt -d -i 2 -ci bin central/bin contract/bin
```

Checks must be clean before every commit: `mix check` (which leaves out the
end-to-end test), `bun run check`, `bin/test`, `bin/check-sql`, `bin/check` in `contract/`; for a change to `central/` or a profile, `bin/test-alert`;
for a change to a script, ShellCheck and shfmt; the end-to-end test too for a change to the uplink, the
contract or `central/`.

## Hard rules

- **Read-only Modbus, with two named exceptions.** Function codes 03/04 only,
  except:
  - `Alavi.Modbus.Selector`: one selector register per write (which
    stored history, snapshot or load-survey entry a meter shows), only from its
    allowlist, with its model's function code and a value in range, sent only
    through `Alavi.Selectors.Session`, which saves the values to put back first.
  - The meter clock, through `Alavi.Modbus.ClockWrite` alone, sent only
    by the daily pass (`Alavi.ClockPass`), where the store switches it on, and
    by hand by `mix alavi.clock_write` (`Alavi.ClockTrial`), to one meter. The collector may move a clock by at most ±2 minutes a day,
    clear of the quarter hours, to NTP time from a check at most 10 minutes
    old, never to its own unsynced clock: an adjust on a 440, a small forced
    set on a 500, which refuses adjusts. A larger step is sent only
    on an operator's command for one meter, after that meter is copied in
    full. Each write is stored raw with the clock read before and after it.

  Never write anything else to a meter.

  One read is outside 03/04: `Alavi.Modbus.UtcOffsetRead`, the UTC offset an
  Elite 500 is set to, by the vendor's function code 65, sent only by the
  daily pass, once per serial that answers. Code 65 also writes
  configuration, so the request is a constant, and nothing else is ever sent
  with that code. The pass writes no 500's clock without +05:30 on record.
- **Never expose Modbus (port 502) to the internet.** Collectors only make outbound connections.
- **Deployment data never enters git:** it lives in the gitignored `data/` and the database, not in code, fixtures or commit messages.
- **Collect cumulative energy registers**, the ones billing takes end − start readings from. Never offer integrated instantaneous power as energy.
- **Import and export are separate quantities everywhere.** Never store or compute only a net figure.
- **Energy uses `Decimal`**, never floats. Convert register values to Decimal at ingestion, losslessly: integer registers as raw ÷ 10^decimals, float registers as the shortest decimal that round-trips at the register's own width. Never round a stored value; rounding is the reader's business.
- **Store each value once, losslessly.** Nothing that can be computed quickly from what is stored (a difference, an offset, a decoded form, a unit the profile fixes): those are views. Keep raw words only where no lossless decode exists. Profiles are immutable versions, and every stored value names the version it was decoded under.
- **Raw readings are immutable.** Corrections, estimates and meter swaps are separate records that reference the raw data.
- **Ingestion is idempotent.** The key is (meter_id, register, timestamp); resent batches must not double-count. Late batches (weeks old) must be accepted, and findable by when they arrived, so that rating can re-rate any open period.
- **Everything time-varying has effective dates:** endpoints, meter installations, CT/PT ratios.
- **Nothing about accounts or people is stored here.** Meters are identified by what a collector can observe (endpoint, unit ID, model, serial, product code); mapping them to accounts is `minkanakku`'s job.
- **Do not guess register addresses.** Every register map entry names its `source`, an ID whose provenance (document, version, section) is recorded outside the repo, and carries `verified_on_device`: the date it was checked against a real meter, or null. Provenance itself is never committed.
  - Record word order, scaling, data type, and holding vs. input register for each entry.
- **A change to a register profile, a decode or a unit alters what consumers are charged:** it sets the energy every charge is computed from. Write and test such changes, and flag them clearly (at the top of the PR description, when there is one).
- **Collector timestamps are measured, not trusted.** The collector checks its clock against an NTP reference at start, daily and after a step, again every 30 minutes while no server answers, and each check is stored raw: its four times and its outcome, answered or not. The OS's own sync status is kept beside it per batch, as what the OS claims. Offsets, and which readings no check grounds, are views.

## Conventions

- Register maps live in `contract/profiles/`; each entry names its source
  ID, or is marked `placeholder: true`.
- Energy is `Decimal` end to end; on the wire, decimal strings.
- The read-only role for `minkanakku` (not built yet) will be an interface:
  change it with the same care as the collector contract.
- Commit messages say what the code does, subject only: no sign-off or
  process notes (those go in the PR description), and nothing about the
  deployment. The repo's history is public.
- Keep this file short: what every session needs, nothing more.
