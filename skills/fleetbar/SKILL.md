---
name: fleetbar
description: Decide which machine should run a job, this Mac or one of the Linux servers and Macs it reaches over SSH, from the FleetBar menu bar app's live readings (free cores, load, available memory, disk, freshness, reachability). Use before starting a build, test suite, container, training run or any other heavy command when more than one machine could take it; when asked which host is free, idle or least loaded; or before handing a task to a VM. Read-only and fast (milliseconds); `fleetbar pick --cores N --memory XG --json` names the best fitting host in data.best, `fleetbar status` gives every reading and `fleetbar doctor` checks the setup.
compatibility: macOS with the FleetBar app; remote hosts over SSH
---

# fleetbar: where to run work

`fleetbar` answers "which machine should run this?" from what the FleetBar
app already reads of this Mac and its SSH hosts. It answers in milliseconds,
prints one JSON envelope on stdout when stdout is not a terminal (`--json`
makes that explicit), and changes nothing.

## 1. Check that it is installed

```bash
command -v fleetbar
fleetbar doctor
```

- `command -v` prints nothing: fleetbar is not installed. Tell the person;
  it ships inside FleetBar.app, and `scripts/install-cli.sh` in FleetBar's
  repository links it to `~/.local/bin/fleetbar`. Do not build or install
  it yourself.
- `doctor` exit 0: ready. Exit 4: something is missing or a host is not
  answering; `data.problems[]` gives each with a `hint`. Exit 12: the app is
  not running; ask the person to open FleetBar. Until then fleetbar still
  answers by sampling each host once itself (a few seconds per call; hosts
  marked `"source": "oneshot"`).

## 2. Run first

`fleetbar doctor` once per session, or when an answer looks wrong. Then one
`fleetbar pick` per placement decision.

## 3. Auth

None. fleetbar reads the running app over an owner-only Unix socket; the app
reaches the hosts with the person's own SSH config. There is no token, no
login and nothing to configure.

## 4. Discovery: host names

`fleetbar hosts` lists the names `--host`, `--only` and `--exclude` take.
A host's name ("Build VM") or its ssh destination (`build-vm`) both work.
An unknown name exits 5 (`HOST_NOT_FOUND`) and its hint lists the names.

## 5. The safe read path

Every command is read-only (`readOnly: true`, `sideEffects: false` in
`fleetbar --schema`). The decision recipe:

1. `fleetbar pick --cores N --memory XG --json`. Add `--disk YG` when the
   job needs space on one disk, `--exclude NAME` or `--only A,B` to narrow.
2. Exit 0: run the work on `data.best`. `data.best.ssh` is the ssh
   destination; when `ssh` is absent, `data.best` is this Mac
   (`kind: "local"`), so run it locally.
3. Exit 4 (`NO_HOST_FITS`, retryable): nothing fits right now. `data.best`
   is null and `data.candidates[].reasons` says why for each host. Wait
   `error.retryAfterMs` (30 s) and ask once more, ask for less, or fall back:
   run it here anyway, queue it, or tell the person. Do not loop.
4. Exit 12: no host answered, or the app's socket failed: run locally or
   report. Exit 10: the app did not answer in time: retry once, then run
   `fleetbar doctor`.
5. Right before a long job, check the chosen host with fresh numbers:
   `fleetbar status --host NAME --refresh --json`.

The fields to read (all of them: [references/schema.md](references/schema.md)):

| Field | Meaning |
| --- | --- |
| `headroom.freeCores` | logical CPUs less the 1-minute load, at least 0 |
| `headroom.availableMemoryBytes` | memory a new process can get |
| `headroom.busy` | load of 0.9 per core or more, under a tenth of memory available, or memory pressure |
| `stale` | the reading is older than `--max-age` (default 120 s); do not trust its numbers. `pick` never chooses a stale host |
| `ageSeconds` | how old the reading is; the app reads every 30 s while its popover is closed, so up to about 40 s is normal |
| `reachable` | the host answered its latest round |
| `source` | `native` (this Mac), `agent` (FleetBar's agent over ssh), `machinestatus` (plain commands over ssh), `oneshot` (the app was not running; fleetbar sampled once itself) |

Every JSON answer has the same five keys: `ok`, `data`, `error`
(`code`, `message`, `retryable`, `retryAfterMs`, `hint`), `warnings[]`
(such as `APP_NOT_RUNNING` or `REFRESH_INCOMPLETE`) and `meta`
(`exitCode`, `version`, `schemaVersion`, ...). Branch on the exit code or
`error.code`, never on message text.

| Exit | Name | What to do |
| --- | --- | --- |
| 0 | SUCCESS | use `data` |
| 1 | GENERAL_ERROR | hosts.json or the app's answer was unreadable; run `fleetbar doctor` |
| 2 | ARG_ERROR | fix the command line (nothing ran); `fleetbar <command> --help` |
| 4 | PRECONDITION | pick: no host fits now (retryable); doctor: setup missing, see `data.problems` |
| 5 | NOT_FOUND | a host name is wrong; `fleetbar hosts` |
| 10 | TIMEOUT | the app did not answer in time (retryable) |
| 12 | UNAVAILABLE | the app or every host is not answering (retryable) |

## 6. Write path

None. fleetbar never runs work, edits hosts or installs anything.
`--refresh` only asks the app to sample sooner (at most one round per host
every 5 s). After a pick, run the work yourself, such as
`ssh "$host" '...'`, as far as the task allows.

## 7. Raw escape hatch

`fleetbar status --json` is the whole snapshot: every reading of every host.
`fleetbar --schema` describes each command, flag, exit code and the JSON
Schema of its `data`. The app's socket protocol under the CLI is in
FleetBar's `docs/agents.md`; use the CLI unless you are writing a wrapper.

## 8. What not to do

- Do not poll in a tight loop. A reading changes every 30 s at most while
  the popover is closed; ask once per decision, and when waiting for room,
  no sooner than `error.retryAfterMs`.
- Do not put `--refresh` in a loop. One refresh before a decision that
  matters is enough; the app ignores more than one round per host every 5 s.
- Do not edit `~/Library/Application Support/FleetBar/hosts.json` by hand.
  The person adds and removes hosts in FleetBar's settings.
- Do not install, update, stop or remove `fleetbar-agent` on a server; the
  app manages it.
- Do not parse the table output or stderr; read the JSON on stdout.
- Do not treat a `stale` or unreachable host's numbers as current.
- Do not ask for `--procs` unless processes matter: it can make the app run
  a round.

## 9. Examples

Pick a host for a 4-core, 8 GiB job and run it there, or here:

```bash
if out=$(fleetbar pick --cores 4 --memory 8G --json); then
  host=$(printf '%s' "$out" | jq -r '.data.best.ssh // empty')
  if [ -n "$host" ]; then ssh "$host" 'cd ~/src/app && make -j4'; else make -j4; fi
else
  printf '%s' "$out" | jq -r '"\(.error.code): \(.error.message) \(.error.hint // "")"'
fi
```

Fresh numbers for one host right before a long job:

```bash
fleetbar status --host build-vm --refresh --json | jq '.data.hosts[0] | {stale, ageSeconds, headroom}'
```

A host other than this Mac with 50 GiB free on one disk, and why each host
fits or not:

```bash
fleetbar pick --disk 50G --exclude "This Mac" --json | jq '.data.candidates[] | {name, fits, reasons}'
```
