# FleetBar for agents: `fleetbar status` and `fleetbar pick`

FleetBar already reads this Mac and every server in hosts.json, all day, at
the pace its power design allows. `fleetbar` hands an agent (Claude Code,
Codex, an Orca worker or coordinator, a script) what FleetBar holds, so the
agent can decide where to run work without sampling the machines itself.

```sh
scripts/install-cli.sh        # links ~/.local/bin/fleetbar to build/FleetBar.app's binary
fleetbar pick --cores 4 --memory 8G      # where would a 4-core, 8 GiB job fit?
fleetbar status                          # every host at a glance
```

## Why a CLI, not MCP

Every agent that would use this has a shell. A CLI needs no server per
session and no setup per client, and its exit status is a decision an
agent can branch on. An MCP server could wrap the same source later for a
client without a shell: the app's snapshot socket (below) is a plain
request-response protocol any wrapper can speak.

## How it gets its answer

- **The app is running** (the usual case): `fleetbar` asks it over a Unix
  domain socket, `~/Library/Application Support/FleetBar/fleetbar.sock`,
  which only the user can reach (a 0700 directory, a 0600 socket, and the
  peer's uid checked on every connection). The app answers from what it
  already holds and samples nothing, in about 10 ms. Each host carries the
  time of its reading (`sampledAt`, `ageSeconds`) and how it was read
  (`source`).
- **`--refresh`** asks the app to run one round now for the hosts named (or
  all) and answers when they finish, within 12 s. The app runs at most one
  such round per host every 5 seconds, and none for a host read in the
  last 5 seconds, so agents calling it in a loop cannot make it sample
  back to back. A refresh costs each server a round (about 1-10 ms of CPU
  with FleetBar's agent on it).
- **`--procs`** adds each host's busiest processes. The app lists processes
  only while its popover or a detail window is open, so otherwise it runs
  one round for them, as `--refresh` does.
- **The app is not running**: `fleetbar` samples every host once itself (two
  rounds a second apart, over ssh, as FleetBar reads a server without its
  agent), says so on stderr and marks every host `"source": "oneshot"` and
  the snapshot `"appRunning": false`. That takes a couple of seconds and
  costs each server a round, so prefer the running app.

A host whose reading is older than `--max-age` seconds (default 120: four
rounds at the default closed interval of 30 s) is `stale`. The app keeps
reading while its popover is closed, every 30 s by default, so a snapshot
is normally under 40 s old; with Low Power Mode, a longer closed interval
in the settings, or a host that stopped answering it can be older.

## `fleetbar status [--json] [--host NAME]... [--procs] [--refresh] [--max-age SECONDS]`

Every host (or the hosts named, by name or ssh destination), as a table or,
with `--json`, as the snapshot below.

```
HOST        KIND   SOURCE         AGE  CPU  LOAD 1m/5m  CORES  FREE    MEM AVAIL/TOTAL  DISK FREE  STATE
This Mac    local  native         5s   31%   4.50/3.75     12   7.5  16.0 GiB/36.0 GiB  327.8 GiB  ok
Build VM    linux  agent          10s   3%   0.50/0.25     16  15.5  54.0 GiB/64.0 GiB  838.2 GiB  ok
Studio Mac  macos  machinestatus  2s   97%  11.00/9.50     10   0.0   2.0 GiB/32.0 GiB   18.6 GiB  busy
Old VM      linux  machinestatus  3h    3%   0.50/0.25     16  15.5  54.0 GiB/64.0 GiB  838.2 GiB  unreachable
```

`STATE` is `ok`, `busy` (see `headroom.busy`), `stale`, `unreachable` (its
latest round failed) or `no data yet`.

## `fleetbar pick [--json] [--cores N] [--memory SIZE] [--disk SIZE] [--only A,B] [--exclude NAME]... [--refresh] [--max-age SECONDS]`

The host with the most headroom for new work, why, and the others.

1. A host is **considered** when it is listed (`--only`, not `--exclude`;
   by name or ssh destination), reachable and not stale.
2. It **fits** when its **free cores** (logical CPUs less the 1-minute
   load, at least 0) reach `--cores`, its **available memory** reaches
   `--memory`, and its roomiest disk has `--disk` free. A requirement left
   out is not checked.
3. Those that fit **rank** by: not busy first, then more free cores, then
   more available memory, then name.

SIZE is a number with K, M, G or T, powers of 1024 as `df -h` counts
(`8G`, `512M`, `1.5T`, `20GiB`), or bytes.

```
pick: Build VM (ssh build-vm)
  15.5 free cores of 16 (5-min load 0.25), 54.0 GiB memory available, 838.2 GiB free on /data
others:
  This Mac: 7.5 free cores of 12 (5-min load 3.75), 16.0 GiB memory available, 327.8 GiB free on /System/Volumes/Data
  Studio Mac: 0.0 free cores of 10 (5-min load 9.50), 2.0 GiB memory available, 18.6 GiB free on /System/Volumes/Data, busy — does not fit: needs 4 free cores, needs 8.0 GiB memory
not considered:
  Old VM: unreachable, stale (use --refresh or a larger --max-age)
```

**Exit status** (both commands): 0 when it answered and, for `pick`, a host
fits; **3** when no host fits; **2** for a usage error (a bad flag, an
unknown host); 1 when there is no answer at all (hosts.json unreadable, the
app refusing the request).

## Using it before starting work

```sh
# Where to run a build that wants 4 cores, 8 GiB and 20 GiB of disk:
if target=$(fleetbar pick --json --cores 4 --memory 8G --disk 20G | jq -r '.pickSSH // "local"'); then
    if [ "$target" = local ]; then make -j4; else ssh "$target" 'cd ~/src/app && make -j4'; fi
else
    echo "no host fits right now" >&2      # exit 3: wait, shrink the job, or run it here anyway
fi

# Right before a long job on a chosen machine, check it with fresh numbers:
fleetbar status --json --host build-vm --refresh | jq '.hosts[0].headroom'

# What is keeping a machine busy:
fleetbar status --host "Studio Mac" --procs
```

- Read `headroom` and `stale` rather than one figure: a host with spare
  cores but `busy: true` is short of memory or under memory pressure.
- `pickSSH` is the ssh destination to run the work on (nil for this Mac);
  `pick` is the host's name in FleetBar.
- Do not poll faster than the data changes: the app reads a host every 30 s
  while its popover is closed (every 3 s while it is open), so asking more
  often than every 10 s returns the same reading. Use `--refresh` before a
  decision that matters, not in a loop.
- A Mac's process list without root holds only the user's own processes
  (`processScope: "user"`); a Linux server's holds everyone's.

## The snapshot, schema version 1

`schemaVersion` changes only when a field changes meaning or goes away;
new fields may appear in version 1. Bytes are bytes, shares are percent
(0-100; a process's CPU is a share of one core and can pass 100), times are
ISO 8601 in UTC, and no value is a localized string. A field a host cannot
report is left out.

Top level:

| Field | Type | Meaning |
| --- | --- | --- |
| `schemaVersion` | int | 1 |
| `generatedAt` | ISO 8601 | when this answer was made |
| `appRunning` | bool | false: the CLI sampled once itself (`source: "oneshot"`) |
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
| `source` | `native`, `agent`, `machinestatus`, `oneshot` | this Mac's kernel, FleetBar's agent on the server, MachineStatus's commands over ssh, or the CLI's own sampling |
| `sampledAt` | ISO 8601? | when the reading below was taken |
| `ageSeconds` | number? | `generatedAt` less `sampledAt` |
| `stale` | bool | no reading, or one older than `maxAgeSeconds` |
| `cpu` | `{percent, user?, system?, idle, iowait?}` | busy share of all CPUs (user, system, nice and, on Linux, I/O wait); `iowait` on Linux only |
| `cores` | `{logical, kinds?}` | logical CPUs; `kinds` on Apple silicon: `[{kind, count}]`, fastest first (`super`, `performance`, `efficiency`) |
| `load` | `{one, five, fifteen, perCore?}` | load averages; `perCore` is `one` over logical CPUs (above 1: work is waiting) |
| `memory` | `{totalBytes, usedBytes, availableBytes, swapUsedBytes, swapTotalBytes, pressure?}` | `availableBytes` is Linux's MemAvailable, on a Mac total less used (cached files are given back on demand); `pressure` on macOS: `normal`, `warning`, `critical` |
| `disks` | `[{mount, totalBytes, freeBytes}]` | main disk first; `freeBytes` is what a user without root can use |
| `network` | `{rxBytesPerSecond, txBytesPerSecond}` | summed over physical interfaces |
| `gpu` | `{percent}`? | the busiest GPU, when its round read GPUs (an open popover or detail window, or an NVIDIA server) |
| `processes` | `[{pid, name, user, cpuPercent, rssBytes?}]`? | only with `--procs`, busiest first |
| `processScope` | `all`, `user` | whether `processes` are every user's or the user's own |
| `headroom` | `{freeCores?, availableMemoryBytes, busy}` | `freeCores`: logical CPUs less the 1-minute load, at least 0. `busy`: load of 0.9 per core or more, under a tenth of memory available, or memory pressure |

An example (made-up hosts; `fleetbar status --json --procs`, two of four
hosts shown):

```json
{
  "appRunning" : true,
  "generatedAt" : "2026-11-30T12:00:00Z",
  "hosts" : [
    {
      "ageSeconds" : 5,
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

`fleetbar pick --json` prints the requirements, `pick` and `pickSSH` (null
when none fits), and every host, those that fit first and best first:

| Field | Meaning |
| --- | --- |
| `name`, `ssh`, `kind` | as in the snapshot |
| `considered` | listed, reachable and fresh |
| `fits`, `rank` | `rank` 1 is the pick; absent for a host that does not fit |
| `reasons` | why not: `excluded`, `notListed`, `unreachable`, `stale`, `cores`, `memory`, `disk` |
| `headroom`, `logicalCores`, `loadFive`, `ageSeconds` | as in the snapshot |
| `maxDiskFreeBytes`, `maxDiskMount` | the roomiest disk |

The JSON example is the output the tests pin (`SnapshotSchemaTests`),
reformatted and cut to two hosts, and a test checks the two match.

## The socket protocol

For a client other than `fleetbar` (an MCP wrapper, say): connect to the
socket, write one line of JSON, read one line of JSON, and the app closes
the connection.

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
