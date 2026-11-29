# FleetBar

A native macOS menu bar monitor for this Mac and for Linux or macOS servers over SSH. Like RunCat, it takes exactly one menu bar icon; everything else is in the popover that opens when you click it.

The popover and the detail window are modelled on the popups of [Stats](https://github.com/exelban/stats) v3 (MIT, © Serhiy Mytrovtsiy): its section titles, ring gauges, history charts, colours and process lists, redrawn in SwiftUI. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The popover is Stats' "Combined modules" popup with one column per host, side by side (up to four fit; more scroll sideways). The modules are rows across the hosts: each starts on the same line in every column, the hosts show the same rows in the same order inside it ("—" where one has no value), and a host without a module (a server's battery, a GPU it cannot read) shows データなし in that row. The popover opens as tall as its columns, up to the screen below the menu bar; only a shorter screen scrolls them:

- **CPU**: system and user over idle as a ring, the load, and a column per logical core in its kind's colour, with the use of each kind of core (efficiency, performance, super) under the columns on Apple silicon (a Mac over SSH reports only its total, shown as a history on a fixed 0–100% scale)
- **Top processes**: the three busiest by CPU with their resident memory (%CPU: 100% is one core; on This Mac the user's own processes, with the app's icon)
- **GPU**: utilisation and memory in use
- **Memory**: app, wired and compressed over free as a ring, swap and the memory pressure
- **Disk**: the main volume's use, and read and write on Stats' mirrored chart (write above, read below, each half with its own labelled bound)
- **Network**: up and down summed over physical interfaces only, so tunnel traffic (Tailscale, VPNs, container bridges) is not counted twice, on the mirrored chart; the local address; for a server the connectivity grid of its last 90 rounds (green answered, red not)
- **Battery** (This Mac): level, state and health

Each section's title has a button that opens the host's detail window at that module.

![The popover with This Mac, a Linux server and a Mac over SSH (sample data)](docs/screenshots/overview.png)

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

- In the popover's settings (the gear in its header): **ホストを追加** lists the `Host` aliases of `~/.ssh/config` (wildcard patterns are skipped), and **設定ファイルを開く** opens hosts.json in your editor. Remove a host from its column's context menu.
- From a shell: `FleetBar --add-host "Build VM=build-vm"`, `FleetBar --remove-host "Build VM"`, `FleetBar --list-hosts`. Adding a name that exists updates its alias.
- Edit hosts.json by hand. The running app picks up changes immediately (it watches the directory) and rereads the file whenever the popover opens. A broken file is reported in the popover and never overwritten.

## Detail window

Click a host's column, its **詳細** button or a section's button (also in the column's context menu) to open its window; doing it again brings the open window forward, at the section's module if you clicked one. A window left open when FleetBar quits is not reopened at the next launch: the app starts with its menu bar item only. The window is laid out like Stats v3's monitoring pane: a sidebar with the host (its status, hostname, release, kernel, uptime, last round and how it is read) and its modules, and the selected module's dashboard and sections in light rounded boxes. The **期間** picker (5分 / 15分 / 1時間) sets the range of every chart, and under the pointer each chart shows the exact values and the time of the nearest round.

![The CPU pane of This Mac (sample data)](docs/screenshots/detail-cpu.png)

- **CPU**: the usage ring with system, user, I/O wait and nice (Linux), the use of each kind of core and how many there are, the load averages; the usage history on a fixed 0–100% axis; one column per logical CPU in its kind's colour (Linux servers and this Mac); the load averages over time with the core count as a dashed line; the busiest processes, sortable by any column, with the full command line in the name's tooltip. The tables are plain SwiftUI rows: SwiftUI's `Table` is AppKit's NSTableView, whose automatic row heights re-entered their own cache whenever a round re-sorted the processes and whenever an accessibility client read cells out of sight, which AppKit says will become an assert.
- **メモリ**: the memory pressure gauge, the usage ring and the parts the platform reports (this Mac: app memory, wired, compressed, tag storage, cached files, free; Linux: used, buffers, cache, available, free), used memory and swap over time, and the processes by resident memory with their change over the range. A process whose memory keeps rising is marked ⚠ and listed under **リークの疑い**: enough samples over enough of the range, a real rise from the first third to the last and most samples ordered upward, so noise, short spikes and restarts (a new pid) do not count. ([screenshot](docs/screenshots/detail-memory.png))
- **ディスク**: read and write now, the totals since boot, their history (write above, read below), and every volume with used, total and percent. ([screenshot](docs/screenshots/detail-disk.png))
- **ネットワーク**: down and up in large type and on the mirrored chart; the connection history, one square per few rounds (green: answered, red: not) with the round trip of each round; the interface, whether it is up, its local address, the traffic since FleetBar started and, for a server, latency and jitter from the rounds' round trips; every interface with its current rates and the bytes it moved since FleetBar started. No public address: that would take a third-party service. ([screenshot](docs/screenshots/detail-network.png))
- **GPU**: utilisation and memory in use, as Stats 3.1 shows them (no renderer or tiler): this Mac from IOKit's `IOAccelerator` statistics, a Mac over SSH from `ioreg`, a Linux server's NVIDIA cards from `nvidia-smi`; otherwise the pane says there is no GPU data. ([screenshot](docs/screenshots/detail-gpu.png))
- **バッテリー** (This Mac): level, power source, state, time to empty or full, health (full charge capacity over design capacity) and cycle count. ([screenshot](docs/screenshots/detail-battery.png))

Each host keeps its last 1,200 rounds (an hour at the open interval) while the app runs, so the charts are filled when a window opens. While a host's window is visible (not closed, minimised or fully covered), that host runs at the open interval with the detail probes; the other hosts keep their own pace:

- A server: the round's command also lists the processes with their command lines, by CPU and by memory. It runs in the same ssh exec channel as MachineStatus's monitor script, after a marker line that keeps MachineStatus's input unchanged, so no extra ssh process starts. While only the popover is open the command lists just the busiest processes with their command lines, for the column's names. Either way it reads the disks' counters (`/proc/diskstats` on Linux, `ioreg -c IOBlockStorageDriver` on a Mac) and a Mac's GPU (`ioreg -c IOAccelerator`); the first probe of a connection also reads a Mac's performance levels (`sysctl hw.perflevelN`) and the interface and address the server routes through (`ip route`/`ip addr` on Linux, `route get default` and `ipconfig getifaddr` on a Mac). None of it needs root.
- This Mac: the popover lists only the user's own processes, read from libproc (macOS hides other users' processes from unprivileged apps). The detail window shows every process by running setuid-root `/bin/ps` at most every 5 seconds, and only while it is visible.

What Stats shows and FleetBar leaves out: CPU frequency and temperatures (they need private interfaces, IOReport and the SMC, which FleetBar does not use rather than show guesses), the public address (a third-party service), per-process disk and network figures (macOS gives them for other users' processes only to root, and per-process network needs `nettop` or a private framework), fans and sensors, Bluetooth and the clock.

The screenshots come from `FleetBar --render-screenshots docs/screenshots`, which draws the views off screen with made-up hosts and addresses from the documentation ranges.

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
.build/release/FleetBar --bench detail 90 --host "This Mac"
```

runs the app's own model and host loops without the UI, with the popover held open or closed, or one host's detail window held visible, for the given number of seconds (after a warm-up round on every host), then prints FleetBar's own CPU time, the CPU time of the children it reaped (the ssh commands for the servers), how many processes it started and its wake-ups per second, all from `proc_pid_rusage` of itself. It uses the hosts in hosts.json and the app's interval settings, and changes nothing. Drawing the popover is not included. `swift scripts/rusage.swift PID SECONDS` measures another process the same way, such as the running app or Stats.

## Checking the real windows: `--check-windows`

```sh
.build/release/FleetBar --check-windows /tmp/fleetbar-check
```

starts the menu bar app, opens its own popover (logging where each module's title sits in every column, and failing when a row's titles are more than a point apart), then a detail window for one host of each kind (this Mac, a Linux server, a Mac over SSH) and turns every window to each of its panes, giving each pane two rounds so its charts and tables update. It logs each window's frame, its hosting view's fitting size, the height its content needs and the screen's visible frame, and each pane's height and pages. It writes PNGs of the popover and of every pane as drawn, page by page where a pane is taller than its window (`detail/HOST-PANE-light-1.png`, …), in light and dark appearance, and exits 1 when a window is collapsed (clearly shorter than its content needs while the screen has room) or a pane shows no data, 2 when a window does not open, or 4 when a window hangs the app: a watchdog on another queue gives each step 20 seconds, then samples the process into `hang-sample.txt` next to the PNGs. A run takes about 80 seconds with the windows on screen, and the app comes to the front for the detail windows; `--popover-only` checks only the popover, in about 12 seconds. The PNGs show your real hosts and figures, so write them outside the repository. A capture draws the windows' own views, so it needs no Screen Recording permission; the popover's material, which the window server draws, comes out as the plain window background.

On macOS 27 the menu bar draws status items in another process and hands a click on FleetBar's to the app as a request for the item's window; neither `performClick` on the item's button nor synthesized mouse events open a `MenuBarExtra` there. After trying `performClick`, the check makes that request itself, through AppKit's private `_requestExpandedInterfaceSession`, so SwiftUI opens and sizes the popover as it does for a click. Only this flag uses it.

## The power design

Stats redraws its menu bar widgets every few seconds all the time. FleetBar only needs fast rounds while someone looks at the popover:

| Situation | Rounds |
| --- | --- |
| Popover open | every 3 s (2/3/5/10 s, set in the popover's settings) |
| Popover closed | every 30 s, only to keep the icon current (15/30/60/120/300 s) |
| Low Power Mode | both intervals doubled |
| Displays asleep, session switched away (fast user switching), Mac asleep | none at all; one immediate round on wake |
| A host fails | backoff from the current interval, doubling per failure, capped at 300 s |
| Opening the popover | every host gets an immediate round |
| A host's detail window visible | that host every 3 s (the open interval) with the detail probes; the others as above |
| First round of a connection (no rates yet) | one quick retry after 2 s |

- Each host has one sleeping task. Its timer tolerance is 10% of the delay while the popover is open and 20% while it is closed, so macOS can coalesce wake-ups (the hosts' rounds usually land together; closed rounds come every 30–36 s).
- This Mac is read from the kernel: CPU ticks and memory from Mach host statistics, swap, load and boot time from sysctl, network counters from `getifaddrs`, disks from `getfsstat`/`statfs`, processes from libproc. Closed and popover rounds start no process, and closed rounds do not list processes at all; the first open round reads them twice, half a second apart. Only This Mac's visible detail window runs `/bin/ps`.
- A server costs one multiplexed ssh channel per round: one SSH master connection per host is shared by all rounds (and by `--json`) and closes 5 minutes after its last use, so a round needs no TCP or SSH handshake.
- Every command runs at utility QoS with a 10 s limit; on timeout its whole process group is terminated. No thread blocks while a command runs.
- The menu bar label depends only on the icon state, which is set only when the symbol changes; nothing animates. The columns, their charts and process lists are published to the popover only while it is open, and a host's history to its detail window only while that window is visible; charts take at most 300 points. The popover's small charts and gauges are drawn with Canvas.
- The disks, the battery, the GPU and the interface are read only in rounds of an open popover or detail window, so a closed popover reads exactly what it read before.
- No telemetry, analytics or network access other than the ssh commands above.

Measured with `--bench` on an Apple silicon Mac monitoring itself, a Linux VM and another Mac over SSH, default intervals, 90 s per state (CPU time as a share of one core, from `proc_pid_rusage`; package idle wake-ups read 0 on Apple silicon):

| State | FleetBar itself | Its children | Total | Interrupt wake-ups/s |
| --- | ---: | ---: | ---: | ---: |
| Popover closed (every host at 30 s) | 0.012% | 0.015% | 0.027% | 0.13 |
| Popover open (every host at 3 s) | 0.25% | 0.14% | 0.39% | 1.87 |
| Detail window of This Mac (`/bin/ps` about every 6 s) | 0.61% | 1.32% | 1.93% | 0.41 |
| Detail window of the Linux server | 0.17% | 0.11% | 0.28% | 0.28 |
| Detail window of the Mac over SSH | 0.14% | 0.12% | 0.26% | 0.24 |
| Stats, for reference (`scripts/rusage.swift`) | 1.7% | 0.07% | 1.8% | 4.7 |

Each state ran side by side with the build before the Stats-style popover and the new readings (`e816ef2`), so both saw the same load: that build used 0.028%, 0.35%, 1.91%, 0.28% and 0.24% in the same runs. The servers answered slowly during these runs (ssh round trips of 2–4 s), so they managed about 14 rounds in 90 s instead of 30; on a normal network the open state measured 0.65–0.69% with the earlier build. The children are the `ssh` commands, one per round for each server, and in This Mac's detail window `/bin/ps`, which costs about 0.07 s of CPU per run on a Mac with 1,200 processes. Drawing the popover and the windows is not included; the app measured from outside with `scripts/rusage.swift` (popover closed) used 0.09–0.12%. Reading This Mac from the kernel instead of through MachineStatus's shell probes took the closed state from 0.46% to 0.04% and the open state from 5.4% to about 0.5%. The Mac was busy with other work, so single runs varied by about a fifth.

### How This Mac is read

- CPU: the busy share of the `HOST_CPU_LOAD_INFO` ticks since the last round (32-bit counters, differenced modulo 2^32).
- Memory: what Activity Monitor calls Memory Used, App Memory (anonymous pages less purgeable ones) plus Wired plus Compressed, plus on Macs with memory tagging (M5 and later) the tag storage macOS reserves (a 32nd of RAM), all from `HOST_VM_INFO64`; the total is `hw.memsize`. Swap is `vm.swapusage`. Against Activity Monitor on an M5 Mac with 64 GiB it was within 0.2 GB.
- Network: the 32-bit byte counters of `getifaddrs`, differenced modulo 2^32 so a wrap between rounds is counted right. An interface whose counter went back after it changed state was re-created and is left out for that round instead of showing a spike. More than 4 GiB on one interface between two rounds would be undercounted; rounds are 3 s apart while the rates are on screen.
- Disks: the mounts from `getfsstat` without waiting on file servers; the shown local ones are read again with `statfs` and `getattrlist`, so a dead network mount cannot block a round. Used is the volume's own space (`ATTR_VOL_SPACEUSED`), as macOS's df shows it: APFS volumes share their container's blocks, so blocks less free blocks would also count the system, VM and Preboot volumes. Available and the capacity (rounded up) are computed as df computes them.
- Per-core use from `host_processor_info`, and the kind of each core from the performance levels (`hw.perflevelN.name` and `.logicalcpu`, read once): the kernel numbers the slowest level's cores first, so on an M5 Pro cpu0–11 are its Performance cores and cpu12–17 its Super cores. macOS refreshes the CPU tick counters about once a second, so two reads less than a second apart can be equal; rounds are seconds apart.
- Only while the popover or a detail window is open: the GPU from IOKit's `IOAccelerator` `PerformanceStatistics`; the disks' bytes read and written from every `IOBlockStorageDriver`'s statistics, differenced between rounds; the battery from IOPowerSources and the `AppleSmartBattery` registry entry (cycle count, design and full charge capacity); the primary interface from configd (`State:/Network/Global/IPv4`) and its address and flags from `getifaddrs`.
- The memory pressure from `kern.memorystatus_vm_pressure_level`.
- Processes for the popover: CPU time and resident memory per process from `proc_pidinfo(PROC_PIDTASKINFO)`, differenced between rounds. macOS answers that call for another user's process only to root, so the list shows this user's processes; WindowServer, kernel_task and root daemons are not among them. The detail window lists them all with setuid-root `/bin/ps`, at most every 5 seconds.
- Hostname from `gethostname` (what `/bin/hostname` prints), the release from `ProcessInfo`, cores from `hw.logicalcpu`.

## Launch at login

Tick **ログイン時に起動** in the popover's settings, behind the gear in its header (uses `SMAppService.mainApp`). It only works for `build/FleetBar.app`; started as a bare binary FleetBar says so instead of registering. macOS may ask you to allow it under System Settings › General › Login Items.

## Troubleshooting

```sh
log stream --level debug --predicate 'subsystem == "local.fleetbar.FleetBar"'
```

shows every round (outcome, failures, popover state), pauses, hosts that stop or start answering, and hosts.json errors.

## Layout

- `Sources/FleetBarCore` — the samplers (`LocalHostSampler`, `LiveLocalSource` and `LocalDevices` for this Mac, `RemoteHostSampler` with MachineStatus over ssh and FleetBar's `RemoteProbe`), the ps, ioreg, diskstats, perflevel and battery parsers, the gauge, mirrored-scale and connectivity-grid math, each host's `HostHistory`, the leak check, chart scales, runners, the host list and hosts.json, the refresh policy, the icon mapping, filters, formatting, the `--json` summaries and the `--bench` report. No UI.
- `Sources/FleetBar` — the app: `main.swift` (CLI or app), the main-actor model that paces each host's loop, the bench, system event observers, the SwiftUI views (`Stats/` holds the Stats-style parts, palette, charts and portals; `Detail/` the detail window), the screenshot renderer and the check of the real windows (`--check-windows`).
- `Tests/FleetBarCoreTests` — Swift Testing tests, including an end-to-end round on this Mac.
- `Tests/FleetBarTests` — tests of the app's views that need a window, such as the detail window's observer surviving the switch from "loading" to the pane.
- `Vendor/Rayon` — Rayon at a pinned commit; only `Foundation/MachineStatus` is used, for the servers. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- `scripts` — `make-app.sh` builds the app bundle; `rusage.swift` measures a running process.
