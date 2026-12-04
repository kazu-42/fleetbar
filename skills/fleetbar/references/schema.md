# fleetbar JSON reference (schema version 1)

`fleetbar --schema` prints the same as JSON Schema; `fleetbar <command>
--schema` prints one command. The host names below are made up. The same
fields come on the owner's Mac and on its servers; what differs on a server
is said where it does.

Conventions: keys are camelCase; bytes are integer bytes; shares are percent
(0-100; a process's CPU is a share of one core and can pass 100); times are
ISO 8601 in UTC; durations are seconds unless the name ends in `Ms`. A field
a host cannot report is left out. `schemaVersion` changes only when a field
changes meaning or goes away; new fields may appear in version 1.

## The envelope

Every JSON answer, success or failure, has exactly these five keys:

| Key | Type | Meaning |
| --- | --- | --- |
| `ok` | bool | true exactly when the exit code is 0 |
| `data` | object or null | the command's data (below); kept on some failures: `pick`'s `NO_HOST_FITS` and `status`'s `ALL_HOSTS_UNREACHABLE` keep it, `doctor` always has its report |
| `error` | object or null | `code` (stable, `UPPER_SNAKE`), `message`, `retryable`, `retryAfterMs` (when worth retrying), `hint` (what to do), `phase: "validation"` for argument errors |
| `warnings` | array | `{code, message, hint?}`: the answer is good but something is worth knowing |
| `meta` | object | `tool` ("fleetbar"), `version`, `schemaVersion`, `command`, `exitCode`, `durationMs`; `help: true` and `schemaRef` on a `--help` stub |

In JSON mode, `--help` prints its text on stderr and a stub envelope on
stdout (`data: null`, `meta.help: true`, `meta.schemaRef: "fleetbar pick
--schema"`).

## `status`: the snapshot

Top level:

| Field | Type | Meaning |
| --- | --- | --- |
| `schemaVersion` | int | 1 |
| `generatedAt` | ISO 8601 | when this answer was made |
| `appRunning` | bool | false: fleetbar sampled once itself (`source: "oneshot"`); on a server, the owner's Mac is not connected |
| `appVersion` | string? | the running app's version |
| `maxAgeSeconds` | number | a host older than this is `stale` (`--max-age`, default 120) |
| `hosts` | array | one entry per host of hosts.json, in its order |

Per host:

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | its name in FleetBar |
| `ssh` | string? | the ssh destination to run work on, from the Mac; absent for the Mac itself and on a server |
| `kind` | `local`, `linux`, `macos` | absent until it has answered once; `local` is the Mac you run fleetbar on (on a server the Mac is `macos`) |
| `release` | string? | "Ubuntu 24.04 LTS", "macOS 26.1" |
| `reachable` | bool | its latest round answered |
| `consecutiveFailures` | int | rounds in a row without an answer |
| `source` | `native`, `agent`, `machinestatus`, `oneshot`, `self`, `fleet` | the Mac's own kernel, FleetBar's agent on the server, plain commands over ssh, fleetbar's own one-off sampling; on a server: `self` for the host fleetbar runs on (read just now), `fleet` for the others (as the Mac last sent them) |
| `agent` | `{state, version?, cli?, skill?, problem?, recorder?}`? | a server's agent (on the Mac): `state` is `checking`, `inUse`, `installing`, `failed`, `unsupported` or `off`; `cli` and `skill` are the versions of fleetbar and its skill FleetBar keeps on that server, `problem` why it could not; `recorder` is `{state, version?, newestAgeSeconds?, checkedAgeSeconds?, problem?}`, the service that records the server while the Mac is away (`running`, `stopped`, `off`, `unsupported` or `failed`): `newestAgeSeconds` runs from its newest ten-minute bucket's end to now and grows until FleetBar next checks (on connect, ten minutes after, then hourly), `checkedAgeSeconds` is the time since it last did |
| `connectivity` | `{path?, interface?, changedAt?, lastRound}`? | This Mac only: whether the Mac itself got out (`reachable` is always true for it). `path` is macOS's network path (`satisfied`, `unsatisfied`, `requiresConnection`), `interface` its kind (`wifi`, `wiredEthernet`, `cellular`, `other`), `changedAt` its last change; `lastRound` is `up` (path there and a server answered), `down` (no path or no server answered, also when every server is down at once) or `unknown` |
| `sampledAt` | ISO 8601? | when the reading was taken |
| `ageSeconds` | number? | `generatedAt` less `sampledAt` |
| `stale` | bool | no reading, or one older than `maxAgeSeconds` |
| `cpu` | `{percent, user?, system?, idle, iowait?}` | busy share of all CPUs; `iowait` on Linux only |
| `cores` | `{logical, kinds?}` | logical CPUs; `kinds` on Apple silicon: `[{kind, count}]`, fastest first |
| `load` | `{one, five, fifteen, perCore?}` | load averages; `perCore` is `one` over logical CPUs (above 1: work is waiting) |
| `memory` | `{totalBytes, usedBytes?, availableBytes, swapUsedBytes, swapTotalBytes, pressure?}` | `pressure` on macOS: `normal`, `warning`, `critical`; `usedBytes` is absent for `fleet` hosts (only what placement needs travels to a server) |
| `disks` | `[{mount, totalBytes, freeBytes}]` | main disk first; `freeBytes` is what a user without root can use |
| `network` | `{rxBytesPerSecond, txBytesPerSecond}` | summed over physical interfaces |
| `gpu` | `{percent}`? | the busiest GPU, when the round read GPUs |
| `processes` | `[{pid, name, user, cpuPercent, rssBytes?}]`? | only with `--procs`: the busiest by CPU (on a server: this host's only) |
| `processScope` | `all`, `user` | whether `processes` are every user's or the user's own (a Mac without root) |
| `headroom` | `{freeCores?, availableMemoryBytes, busy}` | `freeCores`: logical CPUs less the 1-minute load, at least 0. `busy`: load of 0.9 per core or more, under a tenth of memory available, or memory pressure |

## `pick`

| Field | Type | Meaning |
| --- | --- | --- |
| `generatedAt`, `appRunning`, `maxAgeSeconds` | | as in the snapshot |
| `requirements` | `{cores?, memoryBytes?, diskBytes?, only, exclude}` | what was asked |
| `best` | candidate or null | the host to run the work on; null when none fits |
| `candidates` | array of candidates | every host: those that fit, best first, then those that do not, then those not considered |

A candidate:

| Field | Meaning |
| --- | --- |
| `name`, `ssh`, `kind`, `headroom`, `ageSeconds`, `source` | as in the snapshot; `source: "self"` is the host fleetbar runs on |
| `considered` | listed (by `--only`, not `--exclude`), reachable and fresh |
| `fits` | considered and meets every requirement |
| `rank` | 1 for `best`; absent for a host that does not fit |
| `reasons` | why not: `excluded`, `notListed`, `unreachable`, `stale`, `cores`, `memory`, `disk` |
| `logicalCores`, `loadFive` | logical CPUs and the 5-minute load |
| `maxDiskFreeBytes`, `maxDiskMount` | the roomiest disk and where it is |

Ranking: not busy first, then more free cores, then more available memory,
then name. Sizes on the command line are powers of 1024: `8G`, `512M`,
`1.5T`, `20GiB`, or plain bytes.

## `hosts`

`{appRunning, hosts: [{name, ssh?, kind?, source?, reachable?, agent?}]}`.
Without the app, only `name`, `ssh` and this Mac's `kind` are known.

## `doctor`

| Field | Meaning |
| --- | --- |
| `healthy` | no problem of severity `error` |
| `app` | `{running, socketPath, version?}`; on a server: whether the Mac is connected, the agent's socket and the Mac's FleetBar version |
| `cli` | `{version, installedPath, linked, onPath}` |
| `agentVersion` | the agent version this build installs on servers |
| `hosts` | `[{name, kind?, reachable?, stale?, ageSeconds?, source?, agent?}]` |
| `problems` | `[{code, severity, message, hint?}]`; `severity` is `error` or `warning` |
| `server` | on a server only: `{name, connected, snapshotAgeSeconds?, intervalSeconds?, skills: [{path, version?}], recorder?}`: this host's FleetBar name, whether the owner's Mac is sending, how old its snapshot is and how often it comes, the skill in each folder, and the recorder as it answers there and then (the `recorder` object above; `checkedAgeSeconds` is 0) |

`error` is the first problem of severity `error`. Warnings
(`APP_VERSION_MISMATCH`, `AGENT_FAILED`, `AGENT_UNSUPPORTED`,
`SERVER_CLI_FAILED`; on a server `CLI_NOT_ON_PATH`, `CLI_NOT_INSTALLED`,
`SKILL_NOT_INSTALLED`) do not change the exit code.

## `--version`

`{tool, version, schemaVersion, agentVersion}`; with `--format table`, one
line: `fleetbar 0.1.0`.

## Error codes

| Exit | Name | `error.code` |
| --- | --- | --- |
| 1 | GENERAL_ERROR | `HOSTS_FILE_UNREADABLE`, `APP_REFUSED`, `APP_ANSWER_UNREADABLE` |
| 2 | ARG_ERROR | `UNKNOWN_COMMAND`, `UNKNOWN_FLAG`, `UNEXPECTED_ARGUMENT`, `MISSING_VALUE`, `INVALID_VALUE`, `DUPLICATE_FLAG`, `CONFLICTING_FLAGS` |
| 4 | PRECONDITION | pick: `NO_HOST_FITS` (retryable, `retryAfterMs` 30000). doctor: `CLI_NOT_INSTALLED`, `CLI_NOT_ON_PATH`, `HOST_UNREACHABLE`, `HOST_STALE`, `HOSTS_FILE_UNREADABLE`, `APP_ANSWER_UNREADABLE` |
| 5 | NOT_FOUND | `HOST_NOT_FOUND` |
| 10 | TIMEOUT | `APP_TIMEOUT` (retryable) |
| 12 | UNAVAILABLE | status and pick: `ALL_HOSTS_UNREACHABLE`, `APP_UNREACHABLE`, on a server `MAC_NOT_CONNECTED` (`--refresh` or another host while the owner's Mac is not connected) and `SELF_UNREADABLE` (retryable). doctor: `APP_NOT_RUNNING`, `APP_TIMEOUT`, `APP_UNREACHABLE`, on a server `MAC_NOT_CONNECTED` |

An argument error comes before anything runs, and no command changes
anything, so a retry never repeats a side effect.

## Warnings

| `code` | When |
| --- | --- |
| `APP_NOT_RUNNING` | the app is not running: status and pick sampled once themselves; hosts knows only names |
| `MAC_NOT_CONNECTED` | on a server: the owner's Mac is not connected (or has sent nothing for three of its rounds): only this host's readings are current, the others are as the Mac last sent them or missing |
| `SELF_UNREADABLE` | on a server: this host's own statistics could not be read; its entry is as the Mac last sent it |
| `APP_NOT_ANSWERING`, `APP_ANSWER_UNREADABLE` | hosts could not ask the app, so kinds and sources are missing |
| `REFRESH_INCOMPLETE` | `--refresh` or `--procs`: some hosts did not finish a round in time; their readings are older |
