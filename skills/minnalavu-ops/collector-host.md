# Operating a collector host

Placeholders (`<pc>`, `<root>`, `<src>`, `<store>`) are in `SKILL.md`.

## Running commands

The host's SSH shell eats `$` and nested quotes. Send PowerShell through
`pcps`, beside this file, which encodes the script:

    skills/minnalavu-ops/pcps <pc> <<'EOF'
    Get-Service alavi_alavi
    EOF

Copy files with `scp '<pc>:C:/alavi/log/alavi.log' data/…` (forward slashes).
What comes off the host goes into the gitignored `data/`.

## Running a long job

A job that must outlive the SSH session runs as a scheduled task with
`-LogonType S4U`: no window, and it goes on after SSH ends. With
`Interactive` it opens a `cmd` window on the host's desktop, and closing that
kills the job.

    $a = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c cd /d <src>\alavi && mix.bat <task> > <out> 2>&1'
    $p = New-ScheduledTaskPrincipal -UserId '<user>' -LogonType S4U
    $s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 3)
    Register-ScheduledTask -TaskName '<name>' -Action $a -Principal $p -Settings $s
    Start-ScheduledTask -TaskName '<name>'

Remove the task once it has finished.

## What lives where

Under `<root>`:

- `settings.json`: `server.url`, `server.token`, and the paths below.
- `buffer\`: unacknowledged batches; `buffer\control` is where `stop.ps1`
  asks for a quiesce.
- `log\alavi.log`, rotated to `.0`, `.1` at `log.max_file_bytes`;
  `log\status.json`, rewritten as the collector runs. Its `buffer.backlog`
  (batches, bytes, `refused`, `quarantined`, `discarded_files`) and `uplink`
  (last result, next attempt) are the first things to read; `settings` lists
  every setting but the token, which it never shows.

The scripts are in `<src>\alavi\rel\windows\`, not in `<root>`. The service is
`alavi_alavi`.

## Changing settings.json

Read it with `ConvertFrom-Json`, but never write it back with Windows
PowerShell 5's `ConvertTo-Json`: it truncates nesting past depth 2, and
`Set-Content -Encoding UTF8` adds a byte-order mark. Replace the value in the
raw text instead, after checking it occurs exactly once, keep a dated copy,
and write without a BOM:

    $raw = [IO.File]::ReadAllText($f)
    Copy-Item $f "$f.pre-<what>-<date>"
    [IO.File]::WriteAllText($f, $raw.Replace($old, $new), (New-Object Text.UTF8Encoding($false)))

Read it back with `ConvertFrom-Json`. A token goes to the host as a file
(`scp`, read, delete), never on a command line, and is never printed: show
its length and whether it matches.

## Stopping and starting

Only through `stop.ps1`, which asks the collector to quiesce at a round
boundary, then stops the service. Dry run first:

    & powershell -NoProfile -ExecutionPolicy Bypass -File <src>\alavi\rel\windows\stop.ps1 -Root <root>
    & powershell -NoProfile -ExecutionPolicy Bypass -File <src>\alavi\rel\windows\stop.ps1 -Root <root> -Apply
    Start-Service alavi_alavi

Settings are read at start, so a settings change takes effect only after
this. Upgrades go through `upgrade.ps1` beside it, which does the same stop.

## Upgrading across a buffer format change

A release reads only its own buffer format (`@version` in
`alavi/lib/alavi/buffer/codec.ex`) and sets older segments aside unread. When
the new release changes it, the buffer must be empty before the install, and
`stop.ps1` does not ensure that: it stops the service once the pollers have
retired, sent or not. So, after the build and the dry run:

1. Write the UTC time to `<root>\buffer\control\quiesce`, as `stop.ps1` does,
   and wait (up to 150 s) for `quiesced` beside it.
2. Reread `status.json` until the backlog is 0 batches and the last uplink
   result is `stored`. If it does not get there, stop: do not install.
3. Run `upgrade.ps1 -Apply`. It asks for a quiesce again and waits its full
   180 s, since a collector answers only once per start.
4. Check `discarded_files` is 0 in the new `status.json`.

Going back needs the same drain. The store is upgraded before the collector.

## A store the host cannot reach

A store on the Mac is reached through a reverse tunnel to the dev TLS front:

    docker compose up -d postgrest && docker compose --profile uplink up -d uplink
    ssh -o ExitOnForwardFailure=yes -N -R 9443:127.0.0.1:9443 <pc>

with `server.url` `https://localhost:9443/`. Stopping `postgrest` and
`uplink` is a freeze: the collector buffers, as offline.

## Minting the host's token on a shared server

`central/bin/collector-token` hands the JWT secret to `openssl` as an
argument, which any user of the machine can see in the process list. On a
server shared with another project, sign it in a process that reads the
secret itself, with the same header and claims (`{"role":"collector_<id>"}`,
plus `exp` unless it never expires), and test it against `<store>`'s
`/rpc/collector_config` (200 with it, 401 without) before it goes to the host.

## After a change

Check from both ends: `status.json`'s `uplink.result` is `stored` and the
backlog falls; the store's `store.uploads` and `health.collectors` show the
collector. The host's clock may differ from the store's: compare times
across the two only through the clock checks.
