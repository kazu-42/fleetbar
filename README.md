# FleetBar

A native macOS menu bar monitor for this Mac and for Linux or macOS servers over SSH. Like RunCat, it takes exactly one menu bar icon; everything else is in the popover that opens when you click it.

- CPU (with a sparkline of the last 40 rounds), load 1/5/15 and load per core
- Memory used/total in GiB, and swap when it is used
- Up to two disks, skipping pseudo and system mounts (on macOS the data volume is shown instead of the sealed `/`)
- Network down/up summed over physical interfaces only, so tunnel traffic (Tailscale, VPNs, container bridges) is not counted twice
- The three busiest processes, hostname, OS release, uptime and the time of the last round

The icon is a gauge for the busiest reachable host (`gauge.with.dots.needle.0/33/50/67/100percent`) and turns into `exclamationmark.triangle` when a host fails two rounds in a row or hosts.json cannot be read.

Requirements: macOS 14 or later, Swift 6 (Xcode 16 or later). The readings come from Rayon's MachineStatus package, vendored as a git submodule; after cloning run `git submodule update --init`.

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

An unreachable host has only `name` and `reachable: false`. `cpuPercent` is the whole machine (0–100); `load1 / cores` above 1 means work is queuing. Disk byte values are parsed back from df's rounded figures (two or three significant digits). Hosts are sampled in parallel, so the call takes about as long as the slowest host (a couple of seconds over SSH). The exit status is 0 whenever the JSON was printed.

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
- Every command runs at utility QoS with a 10 s limit; on timeout its whole process group is terminated. No thread blocks while a command runs.
- One SSH master connection per host is shared by all rounds (and by `--json`) and closes 5 minutes after its last use, so a round costs one multiplexed channel instead of a TCP and SSH handshake.
- The menu bar label depends only on the icon state, which is set only when the symbol changes; nothing animates. The cards, sparklines and process lists are published to the popover only while it is open.
- No telemetry, analytics or network access other than the ssh and sh commands above.

Measured on an Apple silicon Mac with the popover closed (30 s), this Mac and one Linux VM over Tailscale, 125 s, `proc_pid_rusage` and `top -l 25 -s 5`: FleetBar itself averaged 0.02% CPU and the commands it spawns (`sh`, `ps`, `ssh`) 0.36%, about 0.4% of one core in total; Stats with CPU/network at 3 s and RAM/disk at 5 s averaged 2.1%. Each round on a Mac runs `ps` over all processes three times (that is how MachineStatus reads CPU on macOS), so with the popover open at 3 s FleetBar costs roughly 4% of a core while it is visible; choose 5 or 10 s if that matters.

## Launch at login

Tick **ログイン時に起動** in the popover (uses `SMAppService.mainApp`). It only works for `build/FleetBar.app`; started as a bare binary FleetBar says so instead of registering. macOS may ask you to allow it under System Settings › General › Login Items.

## Troubleshooting

```sh
log stream --level debug --predicate 'subsystem == "local.fleetbar.FleetBar"'
```

shows every round (outcome, failures, popover state), pauses, hosts that stop or start answering, and hosts.json errors.

## Layout

- `Sources/FleetBarCore` — runners (`/bin/sh` and ssh), the host list and hosts.json, the refresh policy, the icon mapping, filters, formatting and the `--json` summaries. No UI.
- `Sources/FleetBar` — the app: `main.swift` (CLI or app), the main-actor model that paces each host's loop, system event observers and the SwiftUI views.
- `Tests/FleetBarCoreTests` — Swift Testing tests, including an end-to-end round on this Mac.
- `Vendor/Rayon` — Rayon at a pinned commit; only `Foundation/MachineStatus` is used. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
