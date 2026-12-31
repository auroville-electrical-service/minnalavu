# Minnalavu (மின்னளவு)

Open-source meter reading for Auroville Electrical Service (AVES).
"Minnalavu" means "electricity measure" in Tamil. It collects and stores what
each meter read, when, and from which collector. Accounts, rating and billing
are a separate project that reads the store through a read-only role and never
writes to it.

- **`alavi/`** (அளவி, "meter"): the on-site collector. Polls Secure Elite
  meters over read-only Modbus (TCP or RTU over TCP), copies the history the
  meters store themselves, checks its own clock against NTP, buffers
  everything on local disk for as long as it is offline, and forwards it over
  HTTPS. A plain OTP app that runs as a Windows service as well as on Linux
  and macOS.
- **`central/`**: the central store. PostgreSQL with TimescaleDB behind
  PostgREST, as SQL migrations with SQL tests: idempotent ingest, a device
  registry with effective dates, health views and an alert job.
- **`contract/`**: the versioned collector ↔ server batch schema, meter
  register profiles and shared fixtures.
- **`kai_alavi/`** (கை அளவி, "hand meter"): a TypeScript library with no I/O
  for a handheld collector app: read-only Modbus requests and replies, the
  identity check, register decode and batches, tested against the same
  contract fixtures as `alavi`.
- **`simulator/`**: a Modbus simulator serving Elite register maps on
  daisy-chained unit ids, with fault injection.
- **`skills/`**: operator procedures.

Each directory has a README with the detail.

## Modbus writes

The collector reads only (function codes 03 and 04, and one fixed request of the
vendor's code 65 that reads an Elite 500's UTC offset,
`Alavi.Modbus.UtcOffsetRead`), with two narrow exceptions: a selector register that chooses which stored entry a meter shows,
from an allowlist and put back afterwards (`Alavi.Modbus.Selector`), and the
meter clock (`Alavi.Modbus.ClockWrite`: a bounded daily adjustment where the store
switches it on, or a set on an operator's command, sent by hand by
`mix alavi.clock_write`).
Nothing else is ever written to a meter.

## Status

Phase 1 (collection) is in pilot: a collector reads meters on site and
forwards to the central store. Every register profile entry is sourced, but
none is yet verified against a meter's display.

## Development

Everything runs in containers ([OrbStack](https://orbstack.dev) or Docker):

```sh
bin/dev alavi mix check            # format, warnings, Credo, Dialyzer, tests (also simulator)
bin/dev kai_alavi bun run check    # Biome, tsc, tests
bin/dev contract bin/check         # contract fixtures

docker compose up -d timescale postgrest mailpit
bin/dev central bin/test           # SQL tests on a fresh database
```

`CLAUDE.md` lists the rest, including the end-to-end test.

## Licence

[0BSD](LICENSE). No attribution required. Contributions are accepted under the
same licence; no CLA.
