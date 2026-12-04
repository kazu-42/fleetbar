---
name: fleetbar
description: Decide which machine should run a job, the owner's Mac or one of the Linux servers and Macs it reaches over SSH, from the FleetBar menu bar app's live readings (free cores, load, available memory, disk, freshness, reachability). Works on the Mac and on each of those servers. Use before starting a build, test suite, container, training run or any other heavy command when more than one machine could take it; when asked which host is free, idle or least loaded; or before handing a task to a VM. Read-only and fast; `fleetbar pick --cores N --memory XG --json` names the best fitting host in data.best, `fleetbar status` gives every reading and `fleetbar doctor` checks the setup.
compatibility: macOS with the FleetBar app; remote hosts over SSH
metadata:
  version: "4"
---

# fleetbar: where to run work

`fleetbar` answers "which machine should run this?" from what the FleetBar
app reads of the owner's Mac and its SSH hosts. It answers in milliseconds,
prints one JSON envelope on stdout when stdout is not a terminal (`--json`
makes that explicit), and changes nothing. It is the same command, with
the same output, on the Mac and on every server FleetBar reads.

## 1. Find it

```bash
command -v fleetbar || ls ~/.local/bin/fleetbar
fleetbar doctor            # or: ~/.local/bin/fleetbar doctor
```

- Non-interactive SSH shells on the servers usually leave `~/.local/bin`
  off PATH: when `fleetbar` is not found, run `~/.local/bin/fleetbar`.
- Neither exists: fleetbar is not installed on this machine. Tell the
  person; do not build or install it yourself. FleetBar.app puts it on the
  Mac (`scripts/install-cli.sh`) and on its servers (its setting
  「サーバーのエージェントにも fleetbar を使わせる」).
- `doctor` exit 0: ready. Exit 4: something is missing or a host is not
  answering; `data.problems[]` gives each with a `hint`. Exit 12: the source
  is not there: on the Mac the app is not running (ask the person to open
  FleetBar); on a server the owner's Mac is not connected (see 5).

## 2. Run first

`fleetbar doctor` once per session, or when an answer looks wrong. Then one
`fleetbar pick` per placement decision.

## 3. Auth

None. fleetbar asks a local socket only the user can reach: on the Mac the
FleetBar app's, on a server its FleetBar agent's. FleetBar reaches the
servers with the person's own SSH config. There is no token, no login,
nothing to configure, and no network port.

## 4. Discovery: host names

`fleetbar hosts` lists the names `--host`, `--only` and `--exclude` take.
They are FleetBar's names, the same on every machine ("This Mac" is the
owner's Mac even when you run fleetbar on a server). An ssh destination
(on the Mac) or this server's hostname (on a server) also works. An unknown
name exits 5 (`HOST_NOT_FOUND`) and its hint lists the names.

## 5. The safe read path

Every command is read-only (`readOnly: true`, `sideEffects: false` in
`fleetbar --schema`). The decision recipe:

1. `fleetbar pick --cores N --memory XG --json`. Add `--disk YG` when the
   job needs space on one disk, `--exclude NAME` or `--only A,B` to narrow.
2. Exit 0: run the work on `data.best`. Where it runs:
   - `source: "self"`: this machine (you are on a server); run it here.
   - `kind: "local"`: the owner's Mac, and you are on it; run it here.
   - otherwise `data.best.ssh` is the ssh destination from the Mac; from a
     server there is no ssh destination: hand the work over through the
     channel you were given (your coordinator), naming `data.best.name`.
3. Exit 4 (`NO_HOST_FITS`, retryable): nothing fits right now. `data.best`
   is null and `data.candidates[].reasons` says why for each host. Wait
   `error.retryAfterMs` (30 s) and ask once more, ask for less, or fall back:
   run it here anyway, queue it, or tell the person. Do not loop.
4. Exit 12: no host answered, or the source is gone: run locally or report.
   Exit 10: no answer in time: retry once, then run `fleetbar doctor`.
5. Right before a long job, check the chosen host with fresh numbers:
   `fleetbar status --host NAME --refresh --json`.

On a server, the other hosts come from the snapshot the owner's Mac sends
with each of its rounds (every 30 s while its popover is closed); the
server itself is read there and then. When the Mac sleeps or FleetBar
quits, that snapshot ages: its hosts turn `stale` after `--max-age` and
`pick` stops choosing them. Without the Mac at all, the answer holds this
server only, with the warning `MAC_NOT_CONNECTED` ("only this host's
readings are current"); `--refresh`, or naming another host, then exits 12.

The fields to read (all of them: [references/schema.md](references/schema.md)):

| Field | Meaning |
| --- | --- |
| `headroom.freeCores` | logical CPUs less the 1-minute load, at least 0 |
| `headroom.availableMemoryBytes` | memory a new process can get |
| `headroom.busy` | load of 0.9 per core or more, under a tenth of memory available, or memory pressure |
| `stale` | the reading is older than `--max-age` (default 120 s); do not trust its numbers. `pick` never chooses a stale host |
| `ageSeconds` | how old the reading is; up to about 40 s is normal |
| `reachable` | the host answered its latest round |
| `source` | `native` (the Mac itself), `agent` / `machinestatus` (a server, as the Mac reads it), `oneshot` (the app was not running; fleetbar sampled once itself), `self` (on a server: this host, just read), `fleet` (on a server: another host, as the Mac last sent it) |

Every JSON answer has the same five keys: `ok`, `data`, `error`
(`code`, `message`, `retryable`, `retryAfterMs`, `hint`), `warnings[]`
(`code`, `message`, sometimes `hint`: `MAC_NOT_CONNECTED`, `APP_NOT_RUNNING`,
`REFRESH_INCOMPLETE`, …) and `meta` (`exitCode`, `version`, `schemaVersion`,
…). Branch on the exit code or `error.code`, never on message text.

| Exit | Name | What to do |
| --- | --- | --- |
| 0 | SUCCESS | use `data` (and read `warnings`) |
| 1 | GENERAL_ERROR | an answer was unreadable; run `fleetbar doctor` |
| 2 | ARG_ERROR | fix the command line (nothing ran); `fleetbar <command> --help` |
| 4 | PRECONDITION | pick: no host fits now (retryable); doctor: setup missing, see `data.problems` |
| 5 | NOT_FOUND | a host name is wrong; `fleetbar hosts` |
| 10 | TIMEOUT | no answer in time (retryable) |
| 12 | UNAVAILABLE | the app, the owner's Mac or every host is not answering (retryable) |

## 6. Write path

None. fleetbar never runs work, edits hosts or installs anything.
`--refresh` only asks FleetBar to read sooner (at most one round per host
every 5 s). After a pick, run the work yourself, such as
`ssh "$host" '...'` on the Mac, as far as the task allows.

## 7. Raw escape hatch

`fleetbar status --json` is the whole snapshot: every reading of every host.
`fleetbar --schema` describes each command, flag, exit code and the JSON
Schema of its `data`. The sockets under the CLI are described in FleetBar's
`docs/agents.md`; use the CLI unless you are writing a wrapper.

## 8. What not to do

- Do not poll in a tight loop. A reading changes every 30 s at most while
  the popover is closed; ask once per decision, and when waiting for room,
  no sooner than `error.retryAfterMs`.
- Do not put `--refresh` in a loop. One refresh before a decision that
  matters is enough; FleetBar ignores more than one round per host every 5 s.
- Do not edit `~/Library/Application Support/FleetBar/hosts.json` by hand.
  The person adds and removes hosts in FleetBar's settings.
- Do not install, update, stop or remove `fleetbar-agent`, `fleetbar` or
  this skill on any machine; FleetBar manages them.
- Do not parse the table output or stderr; read the JSON on stdout.
- Do not treat a `stale` or unreachable host's numbers as current.
- Do not ask for `--procs` unless processes matter: it can make FleetBar run
  a round (on a server it lists this host's processes only).

## 9. Examples

Pick a host for a 4-core, 8 GiB job; run it here when the pick is this
machine:

```bash
fb=$(command -v fleetbar || echo ~/.local/bin/fleetbar)
if out=$("$fb" pick --cores 4 --memory 8G --json); then
  printf '%s' "$out" | jq -r '.data.best | "\(.name) source=\(.source) ssh=\(.ssh // "-")"'
else
  printf '%s' "$out" | jq -r '"\(.error.code): \(.error.message) \(.error.hint // "")"'
fi
```

Fresh numbers for one host right before a long job:

```bash
fb=$(command -v fleetbar || echo ~/.local/bin/fleetbar)
"$fb" status --host build-vm --refresh --json | jq '.data.hosts[0] | {source, stale, ageSeconds, headroom}'
```

Which hosts fit a job that needs 50 GiB on one disk, and why the others do
not:

```bash
fb=$(command -v fleetbar || echo ~/.local/bin/fleetbar)
"$fb" pick --disk 50G --json | jq '.data.candidates[] | {name, fits, reasons, source}'
```
