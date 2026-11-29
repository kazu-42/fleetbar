# FleetBar

A native macOS menu bar monitor for this Mac and for Linux or macOS servers over SSH. Like RunCat, it takes exactly one menu bar icon; everything else is in the popover that opens when you click it.

- CPU (with a sparkline of the last 40 rounds), load 1/5/15 and load per core
- Memory used/total in GiB, and swap when it is used
- Up to two disks, skipping pseudo and system mounts (on macOS the data volume is shown instead of the sealed `/`)
- Network down/up summed over physical interfaces only, so tunnel traffic (Tailscale, VPNs, container bridges) is not counted twice
- The three busiest processes (while the popover is open), hostname, OS release, uptime and the time of the last round

The icon is a gauge for the busiest reachable host (`gauge.with.dots.needle.0/33/50/67/100percent`) and turns into `exclamationmark.triangle` when a host fails two rounds in a row or hosts.json cannot be read.

This Mac is read straight from its kernel, without starting a process. Servers are read over SSH with Rayon's MachineStatus package, vendored as a git submodule; after cloning run `git submodule update --init`.

Requirements: macOS 14 or later, Swift 6 (Xcode 16 or later).

## Build and run

```sh
scripts/make-app.sh          # release build, build/FleetBar.app, ad-hoc signature
open build/FleetBar.app      # starts the menu bar app (no Dock icon)
```

`swift build -c release` and `swift test` work as usual. `.build/release/FleetBar` without arguments also starts the menu bar app, but launch at login only works from `FleetBar.app`.

## Hosts

Hosts live in `~/Library/Application Support/FleetBar/hosts.json`; without the file FleetBar monitors just this Mac. Each entry has a `name` and, for a remote host, the `ssh` alias:

```json
[
  { "name" : "This Mac" },
  { "name" : "Build VM", "ssh" : "build-vm" }
]
```

Three ways to add or remove one:

- In the popover: **ホストを追加** lists the `Host` aliases of `~/.ssh/config` (wildcard patterns are skipped). Remove a host from its card's context menu. **設定ファイルを開く** opens hosts.json in your editor.
- From a shell: `FleetBar --add-host "Build VM=build-vm"`, `FleetBar --remove-host "Build VM"`, `FleetBar --list-hosts`. Adding a name that exists updates its alias.
- Edit hosts.json by hand. The running app picks up changes immediately (it watches the directory) and rereads the file whenever the popover opens. A broken file is reported in the popover and never overwritten.

### What a remote host needs

FleetBar keeps no keys or passwords. It runs `/usr/bin/ssh <alias> <command>` with your `~/.ssh/config`, so keys, users, ports, ProxyJump and Tailscale names all apply. It adds:

```
-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=2
-o ControlMaster=auto -o ControlPath=~/Library/Caches/FleetBar/cm-%C -o ControlPersist=300
-o LogLevel=ERROR -- <alias>
```

`BatchMode` means no prompts: the key must be usable without typing a passphrase (an agent, the macOS keychain, or an unencrypted key), and the host key must already be in `known_hosts`. FleetBar never relaxes host key checking, so an unknown or changed key fails the round. Check an alias with `ssh -o BatchMode=yes <alias> true`.

The server needs a POSIX `/bin/sh`; Linux is read from `/proc`, macOS with its own tools (`ps`, `vm_stat`, `netstat`, `sysctl`, `df`). The commands are wrapped as `/bin/sh -c '…'`, so any login shell works. Nothing is installed on the server.

## For agents: `--json`

```sh
.build/release/FleetBar --json
```

samples every host twice, one second apart (CPU and network are rates), prints one JSON array and exits. It does not start the UI. Example (values made up):

```json
[
  {
    "cores" : 16,
    "cpuPercent" : 23.5,
    "disks" : [
      { "availableBytes" : 150323855360, "mountPoint" : "/", "sizeBytes" : 214748364800, "usedBytes" : 64424509440, "usedPercent" : 30 }
    ],
    "hostname" : "build-vm",
    "kernel" : "Linux",
    "load1" : 3.1, "load5" : 2.8, "load15" : 2.5,
    "memoryTotalBytes" : 68719476736,
    "memoryUsedBytes" : 10737418240,
    "name" : "Build VM",
    "reachable" : true,
    "release" : "Ubuntu 24.04 LTS",
    "rxBytesPerSecond" : 60000,
    "txBytesPerSecond" : 20000,
    "uptimeSeconds" : 86400
  },
  { "name" : "Office Mac", "reachable" : false }
]
```

An unreachable host has only `name` and `reachable: false`. `cpuPercent` is the whole machine (0–100); `load1 / cores` above 1 means work is queuing. This Mac's disk byte values are exact; a server's are parsed back from df's rounded figures (two or three significant digits). Hosts are sampled in parallel, so the call takes about as long as the slowest host (a couple of seconds over SSH). The exit status is 0 whenever the JSON was printed.

## Measuring: `--bench`

```sh
.build/release/FleetBar --bench closed 90
.build/release/FleetBar --bench open 90
```

runs the app's own model and host loops without the UI, with the popover held open or closed, for the given number of seconds (after a warm-up round on every host), then prints FleetBar's own CPU time, the CPU time of the children it reaped (the ssh commands for the servers), how many processes it started and its wake-ups per second, all from `proc_pid_rusage` of itself. It uses the hosts in hosts.json and the app's interval settings, and changes nothing. Drawing the popover is not included. `swift scripts/rusage.swift PID SECONDS` measures another process the same way, such as the running app or Stats.

## The power design

Stats redraws its menu bar widgets every few seconds all the time. FleetBar only needs fast rounds while someone looks at the popover:

| Situation | Rounds |
| --- | --- |
| Popover open | every 3 s (2/3/5/10 s, set in the popover) |
| Popover closed | every 30 s, only to keep the icon current (15/30/60/120/300 s) |
| Low Power Mode | both intervals doubled |
| Displays asleep, session switched away (fast user switching), Mac asleep | none at all; one immediate round on wake |
| A host fails | backoff from the current interval, doubling per failure, capped at 300 s |
| Opening the popover | every host gets an immediate round |
| First round of a connection (no rates yet) | one quick retry after 2 s |

- Each host has one sleeping task. Its timer tolerance is 10% of the delay while the popover is open and 20% while it is closed, so macOS can coalesce wake-ups (the hosts' rounds usually land together; closed rounds come every 30–36 s).
- This Mac is read from the kernel: CPU ticks and memory from Mach host statistics, swap, load and boot time from sysctl, network counters from `getifaddrs`, disks from `getfsstat`/`statfs`, processes from libproc. No round starts a process, and closed rounds do not list processes at all; the first open round reads them twice, half a second apart.
- A server costs one multiplexed ssh channel per round: one SSH master connection per host is shared by all rounds (and by `--json`) and closes 5 minutes after its last use, so a round needs no TCP or SSH handshake.
- Every command runs at utility QoS with a 10 s limit; on timeout its whole process group is terminated. No thread blocks while a command runs.
- The menu bar label depends only on the icon state, which is set only when the symbol changes; nothing animates. The cards, sparklines and process lists are published to the popover only while it is open.
- No telemetry, analytics or network access other than the ssh commands above.

Measured on an Apple silicon Mac monitoring itself, a Linux VM and another Mac over SSH, default intervals: `--bench` of the previous version (This Mac read through MachineStatus's shell probes) and of this one side by side, 90 s per state, twice, averaged. CPU time is a share of one core, from `proc_pid_rusage`:

| | FleetBar itself | Its children | Total | Interrupt wake-ups/s |
| --- | ---: | ---: | ---: | ---: |
| Previous version, popover closed (30 s) | 0.031% | 0.43% | 0.46% | 0.11 |
| This version, popover closed (30 s) | 0.017% | 0.020% | 0.038% | 0.08 |
| Previous version, popover open (3 s) | 0.35% | 5.0% | 5.4% | 0.63 |
| This version, popover open (3 s) | 0.28% | 0.23% | 0.51% | 0.81 |
| Stats, for reference (`scripts/rusage.swift`) | 1.7% | 0.07% | 1.8% | 4.7 |

The children are now only `ssh`, one per round for each server; This Mac starts none. Measured from outside with `scripts/rusage.swift`, the running app (popover closed) used 0.09–0.12%: AppKit adds a little to what the bench shows, and neither includes drawing the popover. The Mac was busy with other work, so single runs varied by about a fifth. Package idle wake-ups read 0 on Apple silicon.

### How This Mac is read

- CPU: the busy share of the `HOST_CPU_LOAD_INFO` ticks since the last round (32-bit counters, differenced modulo 2^32).
- Memory: what Activity Monitor calls Memory Used, App Memory (anonymous pages less purgeable ones) plus Wired plus Compressed, plus on Macs with memory tagging (M5 and later) the tag storage macOS reserves (a 32nd of RAM), all from `HOST_VM_INFO64`; the total is `hw.memsize`. Swap is `vm.swapusage`. Against Activity Monitor on an M5 Mac with 64 GiB it was within 0.2 GB.
- Network: the 32-bit byte counters of `getifaddrs`, differenced modulo 2^32 so a wrap between rounds is counted right. An interface whose counter went back after it changed state was re-created and is left out for that round instead of showing a spike. More than 4 GiB on one interface between two rounds would be undercounted; rounds are 3 s apart while the rates are on screen.
- Disks: the mounts from `getfsstat` without waiting on file servers; the shown local ones are read again with `statfs` and `getattrlist`, so a dead network mount cannot block a round. Used is the volume's own space (`ATTR_VOL_SPACEUSED`), as macOS's df shows it: APFS volumes share their container's blocks, so blocks less free blocks would also count the system, VM and Preboot volumes. Available and the capacity (rounded up) are computed as df computes them.
- Processes: CPU time per process from `proc_pidinfo(PROC_PIDTASKINFO)`, differenced between rounds. macOS answers that call for another user's process only to root, so the list shows this user's processes; WindowServer, kernel_task and root daemons, which `ps` could list because it is setuid root, are not among them.
- Hostname from `gethostname` (what `/bin/hostname` prints), the release from `ProcessInfo`, cores from `hw.logicalcpu`.

## Launch at login

Tick **ログイン時に起動** in the popover (uses `SMAppService.mainApp`). It only works for `build/FleetBar.app`; started as a bare binary FleetBar says so instead of registering. macOS may ask you to allow it under System Settings › General › Login Items.

## Troubleshooting

```sh
log stream --level debug --predicate 'subsystem == "local.fleetbar.FleetBar"'
```

shows every round (outcome, failures, popover state), pauses, hosts that stop or start answering, and hosts.json errors.

## Layout

- `Sources/FleetBarCore` — the samplers (`LocalHostSampler` and `LiveLocalSource` for this Mac, `RemoteHostSampler` with MachineStatus over ssh), runners, the host list and hosts.json, the refresh policy, the icon mapping, filters, formatting, the `--json` summaries and the `--bench` report. No UI.
- `Sources/FleetBar` — the app: `main.swift` (CLI or app), the main-actor model that paces each host's loop, the bench, system event observers and the SwiftUI views.
- `Tests/FleetBarCoreTests` — Swift Testing tests, including an end-to-end round on this Mac.
- `Vendor/Rayon` — Rayon at a pinned commit; only `Foundation/MachineStatus` is used, for the servers. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- `scripts` — `make-app.sh` builds the app bundle; `rusage.swift` measures a running process.
