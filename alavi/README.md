# alavi (அளவி)

On-site meter collector. Polls Secure Elite meters over read-only Modbus
(TCP or RTU over TCP; the writes are an allowlisted selector register,
`Alavi.Modbus.Selector`, and the meter clock, `Alavi.Modbus.ClockWrite`:
*Clock pass* and *Clock trial*, below), keeps every reading in a disk buffer, and sends the
buffered batches over HTTPS to the central server, deleting each only once the
server has stored it. A plain OTP app: runs on Windows, Linux, macOS, and later
on Nerves hardware.

Tests run against `../simulator`: `bin/dev alavi mix check` from the repo root.

## Settings

A release reads all its settings from one file, `settings.json` in the release
root (the directory holding `bin/`), and from nowhere else; see
`Alavi.Settings` for every key. Every key is required, unknown keys are
rejected, and an invalid file stops startup with an error naming the key.
`settings.example.json`, beside it in the release, has every key with invented
values; copy it to `settings.json` and fill it in. In JSON a Windows path's
backslashes are doubled (`"C:\\alavi\\buffer"`), or written as `/`.

**The file holds the collector's token**, which is its identity to the
server. Restrict its ACL (or mode) so that only the account the service runs
as, and administrators, can read it (on Windows, step 1 below). A new
release does not bring a `settings.json`: copy the old one into the new
release root, and restrict the copy too.

A batch the server rejects for good is moved to `<buffer dir>/quarantine/`
with the server's reason beside it, and never deleted; see `Alavi.Uplink.Response`
for which answers count as that.

The polling config the server serves is fetched whenever an answer names a
digest other than the collector's, and once it parses against the loaded
profiles it is saved as `<buffer dir>/config/served.json`
(`Alavi.Config.Saved`); the collector starts from that file whenever there is
one, and from `polling_config` only before the first. A config saved is applied
without a restart: endpoints unchanged by host, port and settings poll on, new
ones start, and a changed or dropped one stops at the end of the round under
way (`Alavi.Pollers.Applier`); a dropped one with selectors owed puts them back
first. One that does not parse
is refused: the collector keeps its config, logs why, and reports the refusal
in each batch until the server serves another. The status page shows both
digests.

Selector values to put back are kept in `<buffer dir>/selectors/`
(`Alavi.Selectors.Store`). A `.restore` file there is a restore owed: the
endpoint shows as faulted until the collector has put the selectors back and
read them back. Never delete one by hand unless the meter's selectors have been
checked and set right some other way.

## Windows service

From the release root, in an administrator's command prompt:

1. Copy `settings.example.json` to `settings.json` and fill it in (or copy
   the old release's). Then leave only Administrators and SYSTEM, the
   service's account, with access to it (SIDs, so the display language does
   not matter):
   `icacls settings.json /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F"`.
   `icacls settings.json` should then list only `BUILTIN\Administrators:(F)`
   and `NT AUTHORITY\SYSTEM:(F)`. Restrict the release root the same way, as
   the service runs there and a crash dump it writes there (`erl_crash.dump`)
   can hold the token:
   `icacls . /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" /grant "*S-1-5-18:(OI)(CI)F"`.
   Not with `/T`: that strips each file's inherited entries and leaves
   files with none, so nothing can run `erlsrv.exe`. If it happened,
   `icacls * /reset /T` makes every file inherit the root's again.
2. With no service running, check the settings: `bin\alavi.bat start` runs the
   collector in the console, and a settings error is printed there. Stop it
   with Ctrl+C.
3. `bin\alavi.bat install` adds the service `alavi_alavi` (LocalSystem,
   automatic start), and prints the path of its `erlsrv.exe`, written
   `erlsrv` below.
4. `erlsrv start alavi_alavi`.

`erlsrv list alavi_alavi` should show `OnFail: restart`, `StopAction:
init:stop().`, the release root as `WorkDir:` and `alavi_alavi` as
`InternalServiceName:`: the release's `bin\alavi.bat` installs the service
with `-onfail restart -stopaction -workdir -internalservicename` (`mix.exs`),
so erlsrv restarts a node that stops on its own, stopping the service stops
the pollers at a round boundary and any copy at an entry boundary with its
session closed (without it the node is killed), a node that halts writes its
`erl_crash.dump` in the release root, and the service starts at boot (under a
generated internal name it does not). A service
installed without these must be removed (`erlsrv remove alavi_alavi`) and
installed again from step 3. A node that stops again within 10 seconds of
being restarted, as one does with an invalid settings file, is left stopped
rather than restarted in a loop: fix the cause (the log, or step 2) and start
it again.

To upgrade to a new release, run `rel\windows\upgrade.ps1` from the clone
(`powershell -ExecutionPolicy Bypass -File rel\windows\upgrade.ps1`; its
`Get-Help -Full` has the arguments and the steps). It moves the old install
aside, lays down the release with the steps above, carries the buffer, the
log, `settings.json` (or one given) and the polling config over, copies the
profiles, and starts and checks the service. Without `-Apply` it only checks
and prints what it would do. It stops the old one with `stop.ps1`, below.

To stop the service for anything else, run `rel\windows\stop.ps1 -Root
<install root>` (`-Apply` to act; `Get-Help -Full` for the rest). It first
asks the collector to quiesce, by a file under the buffer's `control`
directory (`Alavi.Control`, which looks every 30 s): every poller retires, a
copy at its next entry boundary with its session closed, and the collector
answers before the service is told to stop. A file, not a port, because a
collector opens none (*No other listening ports*, below).

## Logs

A release logs to `alavi.log` in the settings' `log.dir`, rotated at
`log.max_file_bytes` with `log.max_files` older files kept (`alavi.log.0` is
the newest of them), timestamps in UTC. Process crashes are logged with their
reason, stacktrace, last message and state; the collector's token is never
shown in them. An invalid settings file stops startup before the log file is
known, so that error goes to standard output (on Windows, see erlsrv's
`-debugtype`). Dev and test log to the console.

An endpoint that cannot be connected to is logged when it goes down, with the
reason, once a day while it stays down, and when it connects again, with how
long it was down and the failed tries by reason (`Alavi.Poller.Outage`). What
cannot be done meanwhile (a copy, a names read, a selector restore tried
again) is not logged each time; a restore owed is named in the line as it goes
down and in each day's. The status page still shows the copy and the restore,
and every missed read is recorded. A restart logs an endpoint still down as newly down.

When an endpoint sends bytes that are not a usable reply (noise, a bad CRC, a
stale transaction id, a reply that does not parse), they are logged in hex
with the endpoint and unit, so a misbehaving device can be diagnosed from the
log alone. `raw_bytes_log` in the settings caps this per endpoint: bytes shown
per line, and lines per window, then one line counting what was suppressed.
An endpoint marked `trailing_crc` in the polling config has a gateway that
pads a Modbus TCP reply with the reply's own RTU CRC: a reply that does not
parse is taken without those one or two bytes when they are exactly that CRC.
Such replies are not logged; each unit's count of them per day goes to the
server with its request latency (`crc_trimmed`). Over Modbus TCP, a reply
that does not parse keeps the connection, so a retry is sent on it.

A meter's rounds fall on slots of the collector's local clock: multiples of
its `interval_ms`, which divides a day, from local midnight (at 6 h, 00:00,
06:00, 12:00, 18:00). It is read once at start, then at each slot; slots
passed while the clock was set forward, or during a long round, come to one
round, and after the clock is set back nothing is read until a later slot.
A meter whose round missed reads for want of an answer (no answer, link
down, busy), before or after some readings, is read again `retry_ms` after
that round, or at its next slot if that comes first, until a round reads it
whole; a meter that answers with exception replies, or is not the meter
configured, is not. A meter that gives no answer at all through two of its
slots in a row (at each slot's own round, and at the retries between) is then
read at its slots only, until it answers a round or a read on demand: one that
times out, stays busy, or whose gateway says it did not reply. A round that
could not reach the endpoint does not count towards the two slots, and is
always followed by a retry, so that a link coming back is noticed. The count
is kept in memory: after a restart a silent meter is retried again.

A meter's identity (product code, serial, energy unit setting) is read every
round, before its registers. Readings carry the serial and product code read.
A serial in the polling config is optional and only an expectation: a
different one read is logged as a warning, and the readings still go under
the serial read. A meter whose identity read fails, or whose serial is empty
or not printable, gives missed reads for that round, with no serial if none
was read.

A meter's software and firmware names and Modbus protocol version (its
profile's `firmware` section) are read after every meter's readings in the
round are recorded: in the first round after start, when the last names read is
a day old, and in the round its serial or product code differs from the last
round's. They go to the
server only when they, or the serial or product code read with them, differ
from the last sent for that endpoint and unit, and always the first after
start. A name the meter does not give (blank, not printable, or exception 02,
no such register) is sent as null; any other refusal fails the names read. A
names read that fails is logged (unless the endpoint is down, which has lines
of its own: *Logs*) and tried again the next round; it is never a missed read,
and readings never wait on it.

A unit listed under an endpoint's `probe` has no profile yet: none of its
registers is read. When the poller starts, and then daily, it is sent every
loaded profile's identity reads, at each profile's own addresses, and the
words or the refusal each got go to the server raw; the store sets its
profile from them.

## Copies

Each meter also stores its own history: billing histories, daily snapshots
and load-survey days. For an endpoint whose `copy` is set, the collector
copies these each day inside the polling config's `copy_window`, by its own
local wall clock (`Alavi.Copy.Run`). Per meter, a visit reads its identity
and its own clock, then for each store opens a selector session
(`Alavi.Selectors.Session`, which saves the values to put back first), scans
the stored stamps newest first, copies the entries not yet copied oldest
first, puts the selectors back, and reads the clock again. A load-survey day
is copied one parameter at a time, and the current day each night for the
intervals the meter's clock has ended.

How far each meter has got is kept per serial in
`<buffer dir>/selectors/copied/<serial>.copied` (`Alavi.Copy.Progress`), saved after
the entries it covers are in the buffer, so a crash copies an entry again
at most once. When a pass ends with nothing left to copy again, its end is
kept beside them, in `<host>_<port>.pass` (`Alavi.Copy.LastPass`), with the
units and profile versions it covered: a collector restarted in the same
window starts no second pass, unless those have changed. A store that fails
closes its session and the visit goes on to the next; the log names the slot,
and the entry or day and parameter, the copy had reached. A read or selector
write that the gateway answers with exception 0A or 0B is sent again, up to
the endpoint's `retries`.
Stopping the collector (`stop.ps1`) ends a copy at an entry boundary with
its session closed. A copy whose session could not be closed leaves a
restore owed (above), and no copy starts until it is done.

The server can also ask, in an ingest answer, for a meter to be read now or
for a range of its stores to be copied again (a fill, run in the next copy
windows until it expires); readings and entries made for a request carry
its ID (`Alavi.Intake`).

## Clock

On Windows each batch's clock status comes from the Windows Time service:
`w32tm /query /status /verbose`, run every `clock.refresh_ms` and cached. An
NTP peer is `ntp`, the local CMOS clock `rtc`, and a free-running clock, a
failure, or output not recognised is `unsynced`, logged once as a warning with
the raw output. Only English output is recognised: the labels change with the
display language. Elsewhere the status is always `unsynced`.

That is what the OS claims. What the clock *is* gets measured: the collector
sends one SNTP query to each of `clock.ntp_servers` in turn (UDP port 123,
outbound only), stopping at the first that answers, at start, every 24 h of
monotonic time, and after the clock steps (the OS clock and monotonic time
disagreeing by more than 2 s across a 60 s watch; at most one such check per
10 min). While no server answers, the check is made again every 30 min. Each
query, answered or not (timed out, unreachable, kiss-o'-death, invalid), goes
to the server in the batch's `clock_checks` with its four times as measured;
offsets are the store's to compute. An empty `clock.ntp_servers` turns the
checks off. The status page shows the last check and the offset it implies, for
display only.

## Clock pass

On an endpoint whose `adjust_clocks` is on, the collector steps its meters'
clocks to NTP time (`Alavi.ClockPass`): when its poller starts, then once a
day, after everything else the endpoint has to do. A clock more than 30 s off
is moved to NTP time, by at most 120 s a day, and only while the meter's own
time is clear of the quarter hours; one more than 2 hours off is left alone.
NTP time is the collector's clock corrected by a check at most 10 minutes old,
made then (trigger `adjust`) if there is none; with no answer, or no
`clock.ntp_servers`, nothing is written.

An Elite 440 is sent an adjust, an Elite 500 a small set, in UTC, to which the
meter adds the offset it is set to. So a 500 is asked that offset first
(`Alavi.Modbus.UtcOffsetRead`), and is written to only if it is +05:30. The
answer goes to the server in the batch's `utc_offset_reads`, and is kept on
disk by the meter's serial. A meter that answered, or refused, is not asked
again; one whose answer did not come is, at the next day's pass.

Each write goes to the server in the batch's `clock_writes`, with the clock
read before and after it. On disk, in `<buffer dir>/selectors/clocks/`:
`<serial>.clock`, the day a meter's clock was last written, saved before the
write is sent, so that a restart sends no second one;
`<host>_<port>.write`, the write itself until it is recorded; `<serial>.offset`,
a 500's UTC offset, or its refusal; and `elite_500.stop`, below.

A meter that refuses a write, or whose clock then reads neither the time sent
nor (unless it confirmed the write) the time it had, gets no more. The log
says `no more writes to its clock`, and says so again each day. To clear it,
delete the `.clock` file the line names. A 500 whose clock reads such a time
after a write also stops the writes to every 500 this collector reads (`no more
writes to any elite_500's clock`): delete both files the lines name. After a
500's offset is corrected on the meter, delete its `.offset` file.

## Clock trial

`mix alavi.clock_write` (`Alavi.ClockTrial`) writes one meter's clock once,
by hand, to see what a write does to it.
It copies the meter in full, checks the time against NTP, reads the meter
clock, writes it (an adjust or, on a 500, a small set, of at most 120 s and
clear of the quarter hours; or a forced set of any size), reads it
again, and copies the meter in full again. Nothing is written unless the
first copy finished and an NTP server answered. The copies, both clock
reads and the NTP check go to a buffer in `--out`, to be drained into a
store like any collector's, where an entry the write changed shows as a
conflict; the write itself and each step's outcome go to
`--out/trial.json`. Switches: `mix help alavi.clock_write`. Never point it
at an endpoint the existing monitoring server polls.

## Status

What the collector is doing is kept in memory and written, every few seconds
when it has changed, to `status.json` in `log.dir`, beside the log: per
endpoint its last rounds and failures, per meter its outcome in the latest
round that polled it (`last_round`), when it is next due
(`next_due_at`, local time with its offset) and whether on a retry
(`retrying`), the serial and product code read, its firmware names as last read and its register values as read, the
raw-bytes lines, the buffer's backlog, the uplink's last and next attempt, the
clock, the release version and the settings (never the token). It is replaced whole (a temporary file renamed
over it), and the recent history in it is lost on restart: the log and the
buffer are the record. Settings files of `schema_version` 1 to 3 are refused,
saying what to add: version 2 added `status`, version 3 `clock.ntp_servers`,
version 4 `status.allow`.

The same is shown as a page: open `http://localhost:8502/` (the port is
`status.port` in the settings) in a browser on the collector's own PC, or, on
a machine whose address is in `status.allow`, `http://<the PC's address>:8502/`. `/status.json` is the same
data as the file. The first page is a **search for a meter**: by its serial or
three characters or more of it, its endpoint's IP address or whole numbers of
it, its unit ID, or several of these (`.18 u5` is unit 5 at an address with 18
in it), at most 50 shown. Below are a strip saying whether the uplink, buffer,
clock, polling config, endpoints and meters are well, and a link to every
endpoint, those not OK marked. It does not refresh itself, which would clear a
search being typed: it says when it was loaded.

`/collector` is the collector's state in full, refreshing itself every few
seconds and kept small however many meters there are: the clock and its last
check, uplink, buffer
backlog (refused, discarded or quarantined batches marked), version and start
time; endpoints and meters counted by state, each meter by the latest round
that polled it (a retry round polls only the meters that gave no answer) and
each endpoint by its meters, down when all were missed or when its last round
could not connect; in full, only what is not OK (each endpoint down, or with units that missed or read
partly, or a serial that is not the one expected, with the reasons); then the
raw-bytes lines and the settings. Each endpoint has its own page,
`/endpoint/<n>` for the `n`th endpoint of the polling config, which refreshes
itself too: a line per meter, linked to its page (serial, a mismatch marked,
last round, last read, next due, missed reads), then its selectors, copies and
framing, last rounds per unit ID, recent failures and request latency.

Each meter has a page too, `/endpoint/<n>/meter/<unit>`, with the product code,
firmware names and register values the collector last read, as they were when
the page was loaded, and where an operator starts and stops a **live view**: voltages,
currents, powers, power factors, angles and THD, read about once a second, in
the rows, units and signs of ConfigView's Instantaneous Values screen, with
four decimals and `-` for not a number. Nothing of it is stored or sent. It
shows the age of the values, and says that the line is in use by the
collector, or that the meter is not answering, rather than show values older
than 3 s. It ends some seconds after the page is closed, after 10 minutes, or
when the nightly copy starts, during which none can start; an endpoint has one
at a time.

What it does not do: starting and stopping a live view is the only thing it
can do, and that only reads. There is no other control: no settings editing,
no "poll now", nothing written to a meter. A request to start or stop must
come from the page itself (its `Origin`, and a token in the page, new at each
start); a page loaded before the collector last started must be reloaded. With
`status.allow` empty it listens on 127.0.0.1 only. With private IPv4 addresses
in it, it listens on the network and answers those machines too, and refuses
every other. There is no login and no TLS: whoever holds an allowed address
sees every page and may start a live view, so admit the same addresses, and no
others, in the PC's firewall. A request whose `Host` is not the PC's address
or name (or `localhost`, on the PC) with the port is refused, so another web
page the browser opens cannot read it. It never shows the token. It shows register
values as read, never consumption or cost, and keeps nothing beyond the recent
history in memory. If `status.port` is already in use, the error is logged and
the collector runs on without the page; `status.json` is still written.

## No other listening ports

A collector only connects outwards; its one listener is the status page, on
127.0.0.1 unless `status.allow` names other machines (above). Its release runs with Erlang distribution off (`rel/env.sh.eex`, `rel/env.bat.eex`) and starts no epmd.
The Windows service is the exception: erlsrv always runs a named node, so
`rel/vm.args.eex` adds `-dist_listen false -start_epmd false`, which keep any
node from listening or starting epmd.

So `bin/alavi remote`, `rpc`, `stop`, `restart` and `pid` do not work: they
need distribution. Stop a collector with `stop.ps1` on Windows (above), its
service manager, or SIGTERM on Linux and macOS. To see what a running collector is doing, read its log file,
and the server's health views for what has reached the server.
