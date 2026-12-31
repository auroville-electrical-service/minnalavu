# Reading a collector's log

The log says what went wrong; `status.json` says what went right, since the
poller does not log a successful read. Read both, and judge a warning only
against what the status says about the same unit.

Placeholders are in `SKILL.md`; reaching the host is `collector-host.md`.

## 1. Fetch

The service writes `log\alavi.log` under `<root>`, rotated at
`log.max_file_bytes` to `alavi.log.0` and `.1`, with `status.json` beside
it. Copy them into the gitignored `data/`, one folder per visit:

    d=data/pc-run-$(date +%Y%m%d); mkdir -p "$d"
    skills/minnalavu-ops/pcps <pc> <<<'Get-ChildItem C:\alavi\log | Format-Table Name,Length,LastWriteTime'
    scp -q '<pc>:C:/alavi/log/alavi.log' '<pc>:C:/alavi/log/status.json' "$d/"

Fetch a rotation too when the current file starts after the time you need.
Log times are UTC.

## 2. Group

A crash or boot report spans several lines. Join each entry onto one line,
then count levels and group the rest by shape, with addresses and numbers
masked:

    cd "$d"
    awk '/^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] /{if(e)print e; e=$0; next}{e=e" ⏎ "$0}END{print e}' alavi.log > entries.txt
    awk '{print $3}' entries.txt | sort | uniq -c
    awk '$3!="[info]"' entries.txt | cut -d' ' -f3- | cut -c1-110 \
      | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?/ADDR/g; s/[0-9]+/N/g' \
      | sort | uniq -c | sort -rn | head -40

Any `[error]` is a finding. Each `[debug]` pair (`ssl_handler`,
`inet_gethost_native_sup`) is one start: match the starts against the
installs and restarts you know of.

## 3. Set aside what is known

These are the collector handling the network as designed. They need a
finding only if their pattern changes:

| Shape | Means |
|---|---|
| `cannot connect to …: {:socket, :timeout}` / `:econnrefused`, later `connected to … again after …` | an endpoint went down or lost power, and came back; logged once each, not per try |
| `still cannot connect to …, down since …` | the same endpoint a day on, once a day |
| `copy … endpoint not reached, copied again in …`, then `tonight's copy ended: unreachable` | the endpoint takes connections and closes them unanswered, or the poller was stopping; one that is down logs neither |
| `copy … not copied: …`, then `units … copied again in …` | a copy the link or gateway failed; only what failed is tried again the same night, after twice as long each time |
| `uplink: batch … not sent … :econnrefused` | no route to the store (no tunnel, store frozen) |
| `no session opened, nothing written: {:moved, …}`, then `… taken as found, to be put back at …` | a selector another client moved: its store is refused until the selector has held one value for 24 hours. One refused for more than a few nights is a finding. |
| `bytes skipped before the reply (stale transaction id)` | a late reply to an abandoned request, discarded |
| `no more writes to its clock: …`, then daily `its clock is not written, for …` | a clock write a meter refused, or that left its clock at a time nobody sent: a finding. Once understood, delete the file the line names to have it written again |
| `no more writes to any elite_500's clock` | a 500's clock read a time nobody sent just after a write: every 500 is stopped. Find out why before deleting the two files the lines name. |
| `its clock is not written, for it is set … s ahead of UTC` / `for it does not give its UTC offset` | a 500 not at +05:30, or that refused the question, daily: a finding, for the meter's settings |
| `its clock is not written, for its UTC offset is not on record: …` | no answer came; asked again the next day. Daily on every 500 behind one gateway: the gateway does not pass function code 65 |
| `a selector restore is owed`, `selector restore failed (attempt N) … :unreachable`, then `selectors restored and read back; nothing owed` | a put-back owed while the endpoint was down, settled when it returned. While it is down only the first try is logged, and the endpoint's own lines end in `; a selector restore is owed`. A restore that never settles is a finding. |

The endpoints that go down and come back, in time order (`connected to` is
`[info]`, so the grouping in §2 leaves it out):

    grep -E 'cannot connect to|connected to .* again after' entries.txt

An endpoint with a `cannot connect` line and no `connected to` after it is
still down, unless the collector stopped or the polling config changed since:
a new poller starts afresh, and logs an endpoint still down once more. The
failed tries by reason, in the daily line and the last, tell an unpowered
endpoint (`:timeout`) from one that refuses. Many short outages of one
endpoint are a finding about its link or power.

A log from before these lines has one `cannot connect to` per try, and the
copier's `endpoint not reached` beside it.

## 4. Cross-check what is left

Find each remaining warning's unit in `status.json` before calling it a
fault:

    jq -r '.endpoints[] | .host as $h | .meters[] | "\($h) \(.unit_id) \(.last_read_at)"' status.json

- **A unit with no `last_read_at` has never answered a poll.** Its copy
  failing (`{:identity, {:exception, 11}}`, the gateway reporting no reply
  from the meter) is the same silence, not a copy fault.
- **A unit that reads in polls but fails its copy** is the interesting one.
  Count its failures and their times: one failure among clean nights is a
  gateway hiccup; the same read failing every night is a finding.
- **`reply rejected (…)` lines carry the reply's bytes.** Compare its length
  with what was asked for (function, byte count, data). Extra bytes after the
  data, or a byte count that differs from the request, is a gateway or
  framing pattern; note which endpoints show it.

Also read the top of `status.json`: `buffer.backlog` (`refused`,
`quarantined`, `discarded_files` all 0; `bytes` against `max_bytes`), and
`uplink` (last result and next attempt).

A meter's `next_due_at` is in the collector's local time with its offset
(`+05:30`), as its poll slots are; `last_read_at` and `as_of` are UTC
(`Z`). Both are exact instants, so compare them parsed, not as text.

## 5. Report

Per finding: the shape, how many times, which endpoints and units, the first
and last time, what `status.json` says of the same units, and whether it
points at a code fix or at the site. Addresses and unit IDs are deployment
data: they go in `_notes/` or `data/`, never in a commit or an issue.
