# FleetBar for agents: `fleetbar`

FleetBar already reads this Mac and every server in hosts.json, all day, at
the pace its power design allows. `fleetbar` hands an agent (Claude Code,
Codex, an Orca worker or coordinator, a script) what FleetBar holds, so the
agent can decide where to run work without sampling the machines itself.

```sh
scripts/install-cli.sh                 # links ~/.local/bin/fleetbar to build/FleetBar.app/Contents/Helpers/fleetbar
fleetbar doctor                        # is the app answering, are the hosts, is anything missing
fleetbar pick --cores 4 --memory 8G    # where would a 4-core, 8 GiB job fit?
fleetbar status                        # every host at a glance
fleetbar hosts                         # the names --host, --only and --exclude take
```

An agent that reads skills gets the short version from
[`skills/fleetbar/SKILL.md`](../skills/fleetbar/SKILL.md): when to use it,
what to run first, the decision recipe and what not to do. This guide is the
whole description. Every command is read-only; there is no auth and no
write path.

## Why a CLI, not MCP

Every agent that would use this has a shell. A CLI needs no server per
session and no setup per client, and its exit status is a decision an
agent can branch on. An MCP server could wrap the same source later for a
client without a shell: the app's snapshot socket (below) is a plain
request-response protocol any wrapper can speak.

## Conventions

`fleetbar` follows Level 1 of the
[CLI Agent Spec](https://cli-agent-spec.github.io/requirements/) as its
[implementation guide](https://cli-agent-spec.github.io/IMPLEMENTING/) lays
it out:

- **Streams.** stdout carries data only. Warnings, progress, the one-line
  error and, in JSON mode, `--help`'s text go to stderr. It never prompts,
  pages or colours.
- **Format.** JSON when stdout is not a terminal, or when `CI` or `NO_COLOR`
  is set; a table or text for a person otherwise. `--format json|table`
  overrides either way, and `--json` is `--format json`. Both may come
  anywhere on the command line.
- **One envelope** for every answer, success or failure (see
  [The envelope](#the-envelope)).
- **Exit codes** that mean one thing each, with a stable `error.code` for
  the cause within each (see [Exit codes](#exit-codes-and-error-codes)).
- **Strict arguments.** An unknown command or flag, a missing or malformed
  value, a flag given twice or two formats that disagree is exit 2
  (ARG_ERROR) with `"phase": "validation"` and a hint, before anything
  runs. Sizes are `8G`, `512M`, `1.5T` or `20GiB` (powers of 1024) or plain
  bytes; `8 GB` and `1e3` are refused rather than guessed at.
- **Self-description.** `fleetbar --help` and `fleetbar <command> --help`
  list the flags and exit codes and end with examples to copy. `fleetbar
  --schema` prints the command tree as JSON: each command's parameters,
  its exit codes with `retryable`, `sideEffects` and the error codes that
  come with them, and the JSON Schema (draft-07) of its `data`; `fleetbar
  <command> --schema` prints one command's entry. `fleetbar --version`
  prints the version (one line on a terminal, an envelope otherwise). A
  bare `fleetbar` prints the help and exits 0.

Where it differs from the spec: keys are camelCase, as the snapshot was
before the envelope, not snake_case; and `pick`'s "no host fits" is a
retryable PRECONDITION (exit 4), since hosts' load changes by the minute.

## How it gets its answer

- **The app is running** (the usual case): `fleetbar` asks it over a Unix
  domain socket, `~/Library/Application Support/FleetBar/fleetbar.sock`,
  which only the user can reach (a 0700 directory, a 0600 socket, and the
  peer's uid checked on every connection). The app answers from what it
  already holds and samples nothing, in a few milliseconds. Each host
  carries the time of its reading (`sampledAt`, `ageSeconds`) and how it was
  read (`source`).
- **`--refresh`** asks the app to run one round now for the hosts named (or
  all) and answers when they finish, within 12 s. The app runs at most one
  such round per host every 5 seconds, and none for a host read in the
  last 5 seconds, so agents calling it in a loop cannot make it sample
  back to back. A refresh costs each server a round (about 1-10 ms of CPU
  with FleetBar's agent on it). A host that does not finish in time keeps
  its older reading, and the answer carries a `REFRESH_INCOMPLETE` warning.
- **`--procs`** adds each host's busiest processes. The app lists processes
  only while its popover or a detail window is open, so otherwise it runs
  one round for them, as `--refresh` does (spaced out from the rounds that
  listed processes, not from a plain refresh a moment before).
- **The app is not running**: `fleetbar` samples every host once itself (two
  rounds a second apart, over ssh, as FleetBar reads a server without its
  agent), says so with an `APP_NOT_RUNNING` warning and marks every host
  `"source": "oneshot"` and the snapshot `"appRunning": false`. That takes a
  couple of seconds and costs each server a round, so prefer the running
  app. `fleetbar doctor` says when it is not running.

A host whose reading is older than `--max-age` seconds (default 120: four
rounds at the default closed interval of 30 s) is `stale`. The app keeps
reading while its popover is closed, every 30 s by default, so a snapshot
is normally under 40 s old; with Low Power Mode, a longer closed interval
in the settings, or a host that stopped answering it can be older.

## `fleetbar status [--host NAME]... [--procs] [--refresh] [--max-age SECONDS]`

Every host (or the hosts named, by name or ssh destination), as a table or,
in JSON, as the snapshot below.

```
HOST        KIND   SOURCE         AGE  CPU  LOAD 1m/5m  CORES  FREE    MEM AVAIL/TOTAL  DISK FREE  STATE
This Mac    local  native         5s   31%   4.50/3.75     12   7.5  16.0 GiB/36.0 GiB  327.8 GiB  ok
Build VM    linux  agent          10s   3%   0.50/0.25     16  15.5  54.0 GiB/64.0 GiB  838.2 GiB  ok
Studio Mac  macos  machinestatus  2s   97%  11.00/9.50     10   0.0   2.0 GiB/32.0 GiB   18.6 GiB  busy
Old VM      linux  machinestatus  3h    3%   0.50/0.25     16  15.5  54.0 GiB/64.0 GiB  838.2 GiB  unreachable
```

`STATE` is `ok`, `busy` (see `headroom.busy`), `stale`, `unreachable` (its
latest round failed) or `no data yet`. It exits 0 with the snapshot, 5 when
a `--host` names no host, and 12 (`ALL_HOSTS_UNREACHABLE`, with the
snapshot still in `data`) when no host answered its latest round.

## `fleetbar pick [--cores N] [--memory SIZE] [--disk SIZE] [--only A,B]... [--exclude NAME]... [--refresh] [--max-age SECONDS]`

The host with the most headroom for new work, why, and the others.

1. A host is **considered** when it is listed (`--only`, not `--exclude`;
   by name or ssh destination), reachable and not stale.
2. It **fits** when its **free cores** (logical CPUs less the 1-minute
   load, at least 0) reach `--cores`, its **available memory** reaches
   `--memory`, and its roomiest disk has `--disk` free. A requirement left
   out is not checked.
3. Those that fit **rank** by: not busy first, then more free cores, then
   more available memory, then name. The first is `data.best`.

```
best: Build VM (ssh build-vm)
  15.5 free cores of 16 (5-min load 0.25), 54.0 GiB memory available, 838.2 GiB free on /data
others:
  This Mac: 7.5 free cores of 12 (5-min load 3.75), 16.0 GiB memory available, 327.8 GiB free on /System/Volumes/Data
  Studio Mac: 0.0 free cores of 10 (5-min load 9.50), 2.0 GiB memory available, 18.6 GiB free on /System/Volumes/Data, busy — does not fit: needs 4 free cores, needs 8.0 GiB memory
not considered:
  Old VM: unreachable, stale
```

It exits 0 when a host fits. When none does it exits **4**
(`NO_HOST_FITS`, retryable after `retryAfterMs`, 30 s: about one closed
round) with `data.best` null and every host's `reasons` in
`data.candidates`; the hint suggests `--refresh` when a host that answers
was ruled out only for being stale. It exits 5 when `--only` or `--exclude`
names no host, and 12 when no listed host answered.

## `fleetbar hosts`

The hosts of hosts.json, the names the other commands take, with what the
app knows of each (without the app: the names and ssh destinations only,
and an `APP_NOT_RUNNING` warning).

```
NAME        SSH         KIND   SOURCE         AGENT
This Mac    -           local  native         -
Build VM    build-vm    linux  agent          inUse 1.0.0
Studio Mac  studio-mac  macos  machinestatus  -
Old VM      old-vm      linux  machinestatus  -
```

## `fleetbar doctor [--max-age SECONDS]`

Whether `fleetbar` can be relied on, in one call: the app and its socket
(running, answering, its version against the CLI's), the agent version
this build installs, each host's answer, freshness and agent, and the setup
that is missing (`~/.local/bin/fleetbar` not installed, or its directory not
on PATH). Each problem has a code, a severity and a hint.

```
problems found
app: running, version 0.1.0 (/Users/you/Library/Application Support/FleetBar/fleetbar.sock)
cli: 0.1.0, /Users/you/.local/bin/fleetbar installed, on PATH
agents: this build installs 1.0.0
  HOST        KIND   REACHABLE  AGE         SOURCE         AGENT
  This Mac    local  yes        5s          native         -
  Build VM    linux  yes        10s         agent          inUse 1.0.0
  Studio Mac  macos  yes        2s          machinestatus  -
  Old VM      linux  no         3h (stale)  machinestatus  -
error: Old VM did not answer its latest round. Hint: Check `ssh old-vm true`; FleetBar keeps trying.
```

It exits 0 when healthy, 12 when the app is not running or not answering
(`APP_NOT_RUNNING`, `APP_TIMEOUT`, `APP_UNREACHABLE`; start it first), and 4
for anything else of severity `error` (`HOST_UNREACHABLE`, `HOST_STALE`,
`CLI_NOT_INSTALLED`, `CLI_NOT_ON_PATH`, ...); `error` is the first such
problem, and `data.problems` lists them all. Warnings (`APP_VERSION_MISMATCH`,
`AGENT_FAILED`, `AGENT_UNSUPPORTED`) do not change the exit code.

## Exit codes and error codes

| Exit | Name | Retryable | `error.code` |
| --- | --- | --- | --- |
| 0 | SUCCESS | | |
| 1 | GENERAL_ERROR | no | `HOSTS_FILE_UNREADABLE`, `APP_REFUSED`, `APP_ANSWER_UNREADABLE` |
| 2 | ARG_ERROR | no | `UNKNOWN_COMMAND`, `UNKNOWN_FLAG`, `UNEXPECTED_ARGUMENT`, `MISSING_VALUE`, `INVALID_VALUE`, `DUPLICATE_FLAG`, `CONFLICTING_FLAGS` |
| 4 | PRECONDITION | pick: yes | pick: `NO_HOST_FITS`; doctor: `HOST_UNREACHABLE`, `HOST_STALE`, `CLI_NOT_INSTALLED`, `CLI_NOT_ON_PATH`, ... |
| 5 | NOT_FOUND | no | `HOST_NOT_FOUND` |
| 10 | TIMEOUT | yes | `APP_TIMEOUT` |
| 12 | UNAVAILABLE | yes (status, pick) | `ALL_HOSTS_UNREACHABLE`, `APP_UNREACHABLE`; on a server `MAC_NOT_CONNECTED`, `SELF_UNREADABLE`; doctor: `APP_NOT_RUNNING`, `APP_TIMEOUT`, on a server `MAC_NOT_CONNECTED` |

No command has a side effect, so every exit is safe to retry as far as the
machines go; `retryable` says whether trying again can give another answer.
`fleetbar --schema` lists the codes per command.

## Using it before starting work

```sh
# Where to run a build that wants 4 cores, 8 GiB and 20 GiB of disk:
if out=$(fleetbar pick --cores 4 --memory 8G --disk 20G); then
    target=$(printf '%s' "$out" | jq -r '.data.best.ssh // "local"')
    if [ "$target" = local ]; then make -j4; else ssh "$target" 'cd ~/src/app && make -j4'; fi
else
    printf '%s' "$out" | jq -r .error.message >&2   # exit 4: wait, shrink the job, or run it here anyway
fi

# Right before a long job on a chosen machine, check it with fresh numbers:
fleetbar status --host build-vm --refresh | jq '.data.hosts[0].headroom'

# What is keeping a machine busy:
fleetbar status --host "Studio Mac" --procs --format table
```

- Read `headroom` and `stale` rather than one figure: a host with spare
  cores but `busy: true` is short of memory or under memory pressure.
- `data.best.ssh` is the ssh destination to run the work on (absent for
  this Mac); `data.best.name` is the host's name in FleetBar.
- Do not poll faster than the data changes: the app reads a host every 30 s
  while its popover is closed (every 3 s while it is open), so asking more
  often than every 10 s returns the same reading. Use `--refresh` before a
  decision that matters, not in a loop.
- A Mac's process list without root holds only the user's own processes
  (`processScope: "user"`); a Linux server's holds everyone's.

## The data, schema version 1

`meta.schemaVersion` (and the snapshot's own `schemaVersion`) changes only
when a field changes meaning or goes away; new fields may appear in version
1. Bytes are bytes, shares are percent (0-100; a process's CPU is a share of
one core and can pass 100), times are ISO 8601 in UTC, and no value is a
localized string. A field a host cannot report is left out.
[`skills/fleetbar/references/schema.md`](../skills/fleetbar/references/schema.md)
lists every field of every command in one place.

### The envelope

| Key | Meaning |
| --- | --- |
| `ok` | true exactly when the exit code is 0 |
| `data` | the command's data below, or null; `pick` keeps it when no host fits, `status` when no host answered, `doctor` always |
| `error` | null, or `{code, message, retryable, retryAfterMs?, hint?, phase?}`; `phase` is `validation` for an argument error |
| `warnings` | `[{code, message}]`: `APP_NOT_RUNNING`, `APP_NOT_ANSWERING`, `APP_ANSWER_UNREADABLE`, `REFRESH_INCOMPLETE` |
| `meta` | `{tool, version, schemaVersion, command?, exitCode, durationMs}`, and `help: true` with `schemaRef` on a `--help` stub |

```json
{"ok":true,"data":{…},"error":null,"warnings":[],"meta":{"tool":"fleetbar","version":"0.1.0","schemaVersion":1,"command":"pick","exitCode":0,"durationMs":2}}
{"ok":false,"data":null,"error":{"code":"UNKNOWN_FLAG","message":"pick has no flag --mem.","retryable":false,"hint":"`fleetbar pick --help` lists its flags.","phase":"validation"},"warnings":[],"meta":{"tool":"fleetbar","version":"0.1.0","schemaVersion":1,"command":"pick","exitCode":2,"durationMs":0}}
```

### `status`: the snapshot

Top level:

| Field | Type | Meaning |
| --- | --- | --- |
| `schemaVersion` | int | 1 |
| `generatedAt` | ISO 8601 | when this answer was made |
| `appRunning` | bool | false: the CLI sampled once itself (`source: "oneshot"`) |
| `appVersion` | string? | the running app's version |
| `maxAgeSeconds` | number | a host older than this is `stale` |
| `hosts` | array | one entry per host of hosts.json, in its order |

Per host:

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | its name in hosts.json |
| `ssh` | string? | the ssh destination to run work on; absent for this Mac |
| `kind` | `local`, `linux`, `macos` | absent until it has answered once |
| `release` | string? | "Ubuntu 24.04 LTS", "macOS 26.1" |
| `reachable` | bool | its latest round answered |
| `consecutiveFailures` | int | rounds in a row without an answer |
| `source` | `native`, `agent`, `machinestatus`, `oneshot`, `self`, `fleet` | this Mac's kernel, FleetBar's agent on the server, MachineStatus's commands over ssh, or the CLI's own sampling; on a server, `self` (that host, read by fleetbar just now) and `fleet` (another, as the Mac last sent it) |
| `agent` | `{state, version?, cli?, skill?, problem?, recorder?}`? | a server's agent as the app last saw it: `checking`, `inUse` (with its version), `installing`, `failed`, `unsupported` or `off`; `cli` and `skill`, the versions of fleetbar and its skill FleetBar keeps on the server, `problem` why it could not; `recorder`, the recorder FleetBar runs there while the Mac is away (`{state, version?, newestAgeSeconds?, checkedAgeSeconds?, problem?}`, `state` one of `running`, `stopped`, `off`, `unsupported`, `failed`): `newestAgeSeconds` is the time from its newest ten-minute bucket's end to now and `checkedAgeSeconds` the time since FleetBar last heard from it; FleetBar asks on connect, once the ten minutes after are over, then hourly, so the first grows between checks and is read with the second |
| `connectivity` | `{path?, interface?, changedAt?, lastRound}`? | This Mac only (the running app): its own way out. FleetBar reads This Mac in its own process, so `reachable` is always true for it; this says whether the Mac itself got out: `path` is the network path macOS reports (`satisfied`, `unsatisfied`, `requiresConnection`), `interface` its kind (`wifi`, `wiredEthernet`, `cellular`, `other`), `changedAt` when it last changed, and `lastRound` This Mac's latest round: `up` (the path was there and a server answered FleetBar's rounds, or there is no server), `down` (no path, or no server answered: also when every server is down at once) or `unknown` (no path yet, or no server round since a resume or a path change). No network name or address |
| `sampledAt` | ISO 8601? | when the reading below was taken |
| `ageSeconds` | number? | `generatedAt` less `sampledAt` |
| `stale` | bool | no reading, or one older than `maxAgeSeconds` |
| `cpu` | `{percent, user?, system?, idle, iowait?}` | busy share of all CPUs (user, system, nice and, on Linux, I/O wait); `iowait` on Linux only |
| `cores` | `{logical, kinds?}` | logical CPUs; `kinds` on Apple silicon: `[{kind, count}]`, fastest first (`super`, `performance`, `efficiency`) |
| `load` | `{one, five, fifteen, perCore?}` | load averages; `perCore` is `one` over logical CPUs (above 1: work is waiting) |
| `memory` | `{totalBytes, usedBytes?, availableBytes, swapUsedBytes, swapTotalBytes, pressure?}` | `availableBytes` is Linux's MemAvailable, on a Mac total less used (cached files are given back on demand); `pressure` on macOS: `normal`, `warning`, `critical` |
| `disks` | `[{mount, totalBytes, freeBytes}]` | main disk first; `freeBytes` is what a user without root can use |
| `network` | `{rxBytesPerSecond, txBytesPerSecond}` | summed over physical interfaces |
| `gpu` | `{percent}`? | the busiest GPU, when its round read GPUs (an open popover or detail window, or an NVIDIA server) |
| `processes` | `[{pid, name, user, cpuPercent, rssBytes?}]`? | only with `--procs`: the busiest by CPU the latest round listed, first to last (three, as the popover's card shows, or up to 15 while the host's detail window is open) |
| `processScope` | `all`, `user` | whether `processes` are every user's or the user's own |
| `headroom` | `{freeCores?, availableMemoryBytes, busy}` | `freeCores`: logical CPUs less the 1-minute load, at least 0. `busy`: load of 0.9 per core or more, under a tenth of memory available, or memory pressure |

An example (made-up hosts; `fleetbar status --procs | jq .data`, two of four
hosts shown):

```json
{
  "appRunning" : true,
  "generatedAt" : "2026-11-30T12:00:00Z",
  "hosts" : [
    {
      "ageSeconds" : 5,
      "connectivity" : { "changedAt" : "2026-11-30T08:12:30Z", "interface" : "wifi", "lastRound" : "up", "path" : "satisfied" },
      "consecutiveFailures" : 0,
      "cores" : {
        "kinds" : [
          { "count" : 8, "kind" : "performance" },
          { "count" : 4, "kind" : "efficiency" }
        ],
        "logical" : 12
      },
      "cpu" : { "idle" : 68.8, "percent" : 31.3, "system" : 10.8, "user" : 20.5 },
      "disks" : [
        { "freeBytes" : 352000000000, "mount" : "/System/Volumes/Data", "totalBytes" : 994000000000 }
      ],
      "gpu" : { "percent" : 18 },
      "headroom" : { "availableMemoryBytes" : 17179869184, "busy" : false, "freeCores" : 7.5 },
      "kind" : "local",
      "load" : { "fifteen" : 3, "five" : 3.75, "one" : 4.5, "perCore" : 0.375 },
      "memory" : {
        "availableBytes" : 17179869184,
        "pressure" : "normal",
        "swapTotalBytes" : 2147483648,
        "swapUsedBytes" : 536870912,
        "totalBytes" : 38654705664,
        "usedBytes" : 21474836480
      },
      "name" : "This Mac",
      "network" : { "rxBytesPerSecond" : 2500000, "txBytesPerSecond" : 600000 },
      "processScope" : "user",
      "processes" : [
        { "cpuPercent" : 96, "name" : "swift-frontend", "pid" : 501, "rssBytes" : 1610612736, "user" : "you" },
        { "cpuPercent" : 12.5, "name" : "Safari", "pid" : 502, "rssBytes" : 2147483648, "user" : "you" }
      ],
      "reachable" : true,
      "release" : "macOS 27.0",
      "sampledAt" : "2026-11-30T11:59:55Z",
      "source" : "native",
      "stale" : false
    },
    {
      "ageSeconds" : 10,
      "consecutiveFailures" : 0,
      "cores" : { "logical" : 16 },
      "cpu" : { "idle" : 97.5, "iowait" : 0.3, "percent" : 2.5, "system" : 0.8, "user" : 1.5 },
      "disks" : [
        { "freeBytes" : 140000000000, "mount" : "/", "totalBytes" : 200000000000 },
        { "freeBytes" : 900000000000, "mount" : "/data", "totalBytes" : 2000000000000 }
      ],
      "headroom" : { "availableMemoryBytes" : 57982058496, "busy" : false, "freeCores" : 15.5 },
      "kind" : "linux",
      "load" : { "fifteen" : 0.13, "five" : 0.25, "one" : 0.5, "perCore" : 0.031 },
      "memory" : {
        "availableBytes" : 57982058496,
        "swapTotalBytes" : 0,
        "swapUsedBytes" : 0,
        "totalBytes" : 68719476736,
        "usedBytes" : 8589934592
      },
      "name" : "Build VM",
      "network" : { "rxBytesPerSecond" : 12000, "txBytesPerSecond" : 3000 },
      "reachable" : true,
      "release" : "Ubuntu 24.04 LTS",
      "sampledAt" : "2026-11-30T11:59:50Z",
      "source" : "agent",
      "ssh" : "build-vm",
      "stale" : false
    }
  ],
  "maxAgeSeconds" : 120,
  "schemaVersion" : 1
}
```

### `pick`

`data.best` is the host to run the work on, or null when none fits;
`data.candidates` holds every host: those that fit, best first, then those
that do not, then those not considered. `data.requirements` is what was
asked (`cores`, `memoryBytes`, `diskBytes`, `only`, `exclude`).

| Candidate field | Meaning |
| --- | --- |
| `name`, `ssh`, `kind` | as in the snapshot |
| `considered` | listed, reachable and fresh |
| `fits`, `rank` | `rank` 1 is `best`; absent for a host that does not fit |
| `reasons` | why not: `excluded`, `notListed`, `unreachable`, `stale`, `cores`, `memory`, `disk` |
| `headroom`, `logicalCores`, `loadFive`, `ageSeconds` | as in the snapshot |
| `maxDiskFreeBytes`, `maxDiskMount` | the roomiest disk |

### `hosts` and `doctor`

`hosts`: `{appRunning, hosts: [{name, ssh?, kind?, source?, reachable?, agent?}]}`.

`doctor`: `{healthy, app: {running, socketPath, version?}, cli: {version,
installedPath, linked, onPath}, agentVersion, hosts: [{name, kind?,
reachable?, stale?, ageSeconds?, source?, agent?}], problems: [{code,
severity, message, hint?}], server?}`; `server` only on a server (see
[On a server](#on-a-server)).

The JSON example is the output the tests pin (`SnapshotSchemaTests`),
reformatted and cut to two hosts, and a test checks the two match; another
pins `pick`'s.

## On a server

FleetBar keeps an ssh channel open to every server it reads with its agent
(`fleetbar-agent stream`, see the README). With the setting
**サーバーのエージェントにも fleetbar を使わせる** on (the default), that
channel carries the fleet too, so `fleetbar` on the server answers for
every host, with the same commands, envelope, exit codes and schema. The
server never reaches the Mac and no port is opened: everything travels on
the channel the Mac started.

- **What FleetBar installs** there, on each connection's first round and
  checked against this build's SHA-256 as the agent is:
  `~/.local/bin/fleetbar`, a link to `fleetbar-agent` (the agent answers as
  the CLI when it is started by that name), and the fleetbar skill in
  `~/.agents/skills/fleetbar` (Codex reads that folder) and
  `~/.claude/skills/fleetbar` (Claude Code). A `fleetbar` or a skill folder
  that is not FleetBar's is left as it is. FleetBar's settings and the
  Mac's `fleetbar doctor` show each server's versions (`agent.cli`,
  `agent.skill`) or why they could not be installed (`agent.problem`).
- **The recorder.** With the setting
  **Mac が寝ている間もサーバーで記録する** on (the default), FleetBar also
  runs `fleetbar-agent record` there as a user service (a systemd user
  unit, `~/.config/systemd/user/fleetbar-recorder.service`, or a
  LaunchAgent, `~/Library/LaunchAgents/local.fleetbar.recorder.plist`),
  which keeps the host's readings every ten minutes while the Mac is
  away, for FleetBar's 24-hour and 7-day charts. `doctor` there reports it
  in `data.server.recorder` (asked there and then, so its
  `checkedAgeSeconds` is 0; it warns `RECORDER_NOT_RUNNING` when the
  service is installed but does not answer); the Mac's `status` and
  `doctor` in each server's `agent.recorder`, as FleetBar last heard from
  it (`RECORDER_NOT_RUNNING`, `RECORDER_FAILED`). Nothing of it reaches the
  snapshot's readings.
- **PATH.** Non-interactive ssh shells usually leave `~/.local/bin` off
  PATH; there, call `~/.local/bin/fleetbar`.
- **Where the answers come from.** The other hosts come from the line the
  Mac sent with its latest round (`"source": "fleet"`). Their age is their
  age when the Mac made the line, on the Mac's clock, plus the time since
  the line arrived, on the server's, so the two clocks never meet. The
  server itself comes from a reading fleetbar takes there and then (two of
  the agent's rounds 0.1 s apart, `"source": "self"`), so it is right even
  when the snapshot is old. Only what placement needs travels: no process
  list, no address, no ssh destination, no `memory.usedBytes`, no history;
  `--procs` lists the server's own processes. The history behind the
  detail window's 24-hour and 7-day charts stays on the Mac: neither the
  snapshot nor the line to the servers carries it.
- **Without the Mac.** No stream runs (FleetBar quit, the host was removed,
  the connection dropped), or the stream has had no line for three of the
  Mac's rounds and 15 s (asleep or away). `status`, `pick` and `hosts` then
  answer with the server alone (or the others as the Mac last sent them,
  stale once older than `--max-age`) and the warning `MAC_NOT_CONNECTED`,
  whose hint says "only this host's readings are current"; `pick` still
  works over the fresh hosts. `--refresh`, or naming another host, exits 12
  `MAC_NOT_CONNECTED`. `doctor` exits 12 and says in `data.server` whether
  the Mac is connected and how old its snapshot is.
- **`--refresh`** sends FleetBar a request up the channel (at most once
  every 5 s); FleetBar runs the hosts' rounds as for a refresh on the Mac
  (the same limits) and answers with a new line; fleetbar waits for it up
  to 12 s, then answers with what it has and `REFRESH_INCOMPLETE`.
- **`doctor`** on a server reports `data.server`: its name in FleetBar,
  whether the Mac is connected, the snapshot's age, how often a line comes,
  and the skill version in each folder; a `fleetbar` off PATH and a missing
  skill are warnings there.

### The agent's channel

On top of the round protocol (README, "The servers' agent"), protocol 2
adds two lines:

```
fleet {"v":1,"generatedAt":"…","you":"Build VM","appVersion":"0.1.0","intervalSeconds":30,"refreshed":3,"hosts":[{"name":"This Mac","kind":"macos","reachable":true,"sampledAt":"…","cpu":{…},"cores":{…},"load":{…},"memory":{"totalBytes":…,"availableBytes":…,"swapUsedBytes":…,"swapTotalBytes":…},"disks":[…],"network":{…},"headroom":{…}},…]}
{"event":"refresh","id":3,"hosts":["Studio Mac"]}
```

Since agent 1.2.0 FleetBar may also ask for the buckets the server's
recorder kept, when a stream connects and every hour after:

```
history 7 since=1796126400
{"history":{"lines":["1796126400\tr\t1\t1\tcpu=12.5,12.5,12.5,1\t…",…],"recorder":{"interval":600,"newest":1796130000,"pending":0,"started":1796000000,"version":"1.2.0"}},"id":7}
```

The agent asks the recorder to write what it holds (over the recorder's
own socket), then answers with the ten-minute buckets from `since` on:
the recorder's lines only, at most the last eight days, 1,152 buckets and
2 MiB. FleetBar takes only lines that read as a recorder's finished
ten-minute buckets from `since` on (the end of the newest it has), keeps
them beside its own, and draws them where it has no rounds.

FleetBar writes the `fleet` line in the same write as a round's request,
and on its own after a refresh the server asked for; it gets no reply
unless the agent refuses it (one error line without an id). The agent
reads it strictly: at most 64 KiB, version 1, at most 64 hosts with
distinct names and 16 disks each, no host of kind `local`; a line it
refuses leaves the last good one in place. The agent writes an `event`
line only for fleetbar's `--refresh`; FleetBar reads it strictly too (at
most 4 KB) and ignores anything else.

### The server's socket

`~/.cache/fleetbar/fleetbar.sock` (a 0700 directory, a 0600 socket, the
peer's uid checked), served by the agent's stream from its first `fleet`
line until the stream ends. The newest stream on a host takes the socket
over (an older one may be left from a connection that died while the Mac
slept), and one whose socket file is gone serves again on its next line.
It speaks the request below and answers with
`{"schemaVersion":1,"line":{…},"receivedSecondsAgo":12.5,"refreshed":true}`.

## The socket protocol

For a client other than `fleetbar` (an MCP wrapper, say): connect to the
socket (the app's on the Mac, the agent's on a server), write one line of
JSON, read one line of JSON, and the other end closes the connection.

```json
{"request":"snapshot","schemaVersion":1,"hosts":["Build VM"],"processes":false,"maxAge":120}
{"request":"refresh","schemaVersion":1,"hosts":null,"processes":true,"maxAge":0,"timeout":12}
```

`request` is `snapshot` (what the app holds, nothing sampled) or `refresh`
(a round now for the hosts whose reading is older than `maxAge` or lacks
processes when `processes` is true, at most one per host every 5 s, waited
for up to `timeout` seconds, at most 30). `hosts` names hosts by name or ssh
destination, null for all. The answer is the snapshot above, or
`{"schemaVersion":1,"error":"…"}` for a request it refuses: a line over 4 KB,
not JSON, another `schemaVersion`, more than 64 hosts, or values out of
range. A connection that sends no line within 2 s is closed with an error.
While nobody connects, the socket costs nothing: the app's listener is a
dispatch source that wakes it only for a connection, and nothing is written
to disk for it.
