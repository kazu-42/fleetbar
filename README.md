# FleetBar

A native macOS menu bar monitor for this Mac and for Linux or macOS servers over SSH. Like RunCat, it takes exactly one menu bar icon; everything else is in the popover that opens when you click it.

The popover and the detail window are modelled on the popups of [Stats](https://github.com/exelban/stats) v3 (MIT, © Serhiy Mytrovtsiy): its section titles, ring gauges, history charts, colours and process lists, redrawn in SwiftUI. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The popover is Stats' "Combined modules" popup with one column per host, side by side (up to four fit; more scroll sideways). The modules are rows across the hosts: each starts on the same line in every column, the hosts show the same rows in the same order inside it ("—" where one has no value), and a host without a module (a server's battery, a GPU it cannot read) shows データなし in that row. The popover opens as tall as its columns, up to the screen below the menu bar; only a shorter screen scrolls them:

- **CPU**: system and user over idle as a ring, the load, and a column per logical core in its kind's colour, with the use of each kind of core (efficiency, performance, super) under the columns on Apple silicon (a Mac over SSH reports only its total, shown as a history on a fixed 0–100% scale)
- **Top processes**: the three busiest by CPU with their resident memory (%CPU: 100% is one core; on This Mac the user's own processes, with the app's icon)
- **GPU**: utilisation and memory in use
- **Memory**: app, wired and compressed over free as a ring, swap and the memory pressure
- **Disk**: the main volume's use, and read and write on Stats' mirrored chart (write above, read below, each half with its own labelled bound)
- **Network**: up and down summed over physical interfaces only, so tunnel traffic (Tailscale, VPNs, container bridges) is not counted twice, on the mirrored chart; the local address; the connectivity grid of the last 90 rounds: for a server green where it answered and red where not, for This Mac whether it could get out (see [This Mac's connection](#this-macs-connection))
- **Battery** (This Mac): level, state and health

Each section's title has a button that opens the host's detail window at that module.

![The popover with This Mac, a Linux server and a Mac over SSH (sample data)](docs/screenshots/overview.png)

The icon is a gauge for the busiest reachable host (`gauge.with.dots.needle.0/33/50/67/100percent`) and turns into `exclamationmark.triangle` when a host fails two rounds in a row or hosts.json cannot be read.

This Mac is read straight from its kernel, without starting a process. A server is read by FleetBar's own small agent, `fleetbar-agent`, which FleetBar starts over the server's SSH connection and installs in `~/.local/bin` (see [The servers' agent](#the-servers-agent-fleetbar-agent)); while the agent cannot be used, with Rayon's MachineStatus package over SSH, vendored as a git submodule; after cloning run `git submodule update --init`.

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

Click a host's column, its **詳細** button or a section's button (also in the column's context menu) to open its window; doing it again brings the open window forward, at the section's module if you clicked one. A window left open when FleetBar quits is not reopened at the next launch: the app starts with its menu bar item only. The window is laid out like Stats v3's monitoring pane: a sidebar with the host (its status, hostname, release, kernel, uptime, last round and how it is read) and its modules, and the selected module's dashboard and sections in light rounded boxes. The **期間** picker (5分 / 15分 / 1時間 / 24時間 / 7日) sets the range of every chart. Up to an hour the charts draw the rounds themselves, and under the pointer each chart shows the exact values and the time of the nearest round. **24時間** and **7日** draw the host's history buckets (below): each series' mean as a line with a faint band from its least to its most, five-minute groups over a day and half-hour groups over a week, so a chart holds at most 340 marks and a short peak still shows in the band. Where there is no data (the Mac asleep, FleetBar not running, the host not answering) the chart is shaded and labelled **データなし**; a line never bridges it and nothing is drawn as zero. The time axis shows hours over a day and days over a week, and under the pointer the read-out gives the stretch with each series' mean, least and most, or データなし. The sections built from the rounds' process lists (上位プロセス, リークの疑い with the change over the range, プロセスごとの読み書き) need the rounds, so over 24時間 and 7日 a short note stands in their place.

![The CPU pane of This Mac (sample data)](docs/screenshots/detail-cpu.png)

![The CPU pane of This Mac over 24 hours, with the nights it slept and a stretch FleetBar was not running (sample data)](docs/screenshots/detail-cpu-day.png)

The same pane over 7 days: [detail-cpu-week.png](docs/screenshots/detail-cpu-week.png); a server's network pane over 24 hours: [detail-network-day.png](docs/screenshots/detail-network-day.png).

- **CPU**: the usage ring with system, user, I/O wait and nice (Linux), the use of each kind of core and how many there are, the load averages; the usage history on a fixed 0–100% axis; one column per logical CPU in its kind's colour (Linux servers and this Mac); the load averages over time with the core count as a dashed line; the busiest processes, sortable by any column, with the full command line in the name's tooltip. The tables are plain SwiftUI rows: SwiftUI's `Table` is AppKit's NSTableView, whose automatic row heights re-entered their own cache whenever a round re-sorted the processes and whenever an accessibility client read cells out of sight, which AppKit says will become an assert.
- **メモリ**: the memory pressure gauge, the usage ring and the parts the platform reports (this Mac: app memory, wired, compressed, tag storage, cached files, free; Linux: used, buffers, cache, available, free), used memory and swap over time, and the processes by resident memory with their change over the range. A process whose memory keeps rising is marked ⚠ and listed under **リークの疑い**: enough samples over enough of the range, a real rise from the first third to the last and most samples ordered upward, so noise, short spikes and restarts (a new pid) do not count. ([screenshot](docs/screenshots/detail-memory.png))
- **ディスク**: read and write now, the totals since boot, their history (write above, read below), and every volume with used, total and percent. ([screenshot](docs/screenshots/detail-disk.png))
- **ネットワーク**: down and up in large type and on the mirrored chart; the connection history, one square per few rounds (a server's green: answered, red: not; This Mac's: whether it could get out) with the round trip of each round (This Mac's: the time its round took); for This Mac, **経路の変化**, the latest changes of its network path (see [This Mac's connection](#this-macs-connection)); the interface, whether it is up, its local address, the traffic since FleetBar started and, for a server, latency and jitter from the rounds' round trips; every interface with its current rates and the bytes it moved since FleetBar started. No public address: that would take a third-party service. ([screenshot](docs/screenshots/detail-network.png))
- **GPU**: utilisation and memory in use, as Stats 3.1 shows them (no renderer or tiler): this Mac from IOKit's `IOAccelerator` statistics, a Mac over SSH from `ioreg`, a Linux server's NVIDIA cards from `nvidia-smi`; otherwise the pane says there is no GPU data. ([screenshot](docs/screenshots/detail-gpu.png))
- **センサー** (a Linux server read by its agent): every temperature its hwmon chips report without root (an NVMe drive's, a CPU's `k10temp` or `coretemp`), by chip and label. The pane is there only where some are read. ([screenshot](docs/screenshots/detail-sensors.png))
- **バッテリー** (This Mac): level, power source, state, time to empty or full, health (full charge capacity over design capacity) and cycle count. ([screenshot](docs/screenshots/detail-battery.png))

The disk pane of This Mac and of a server read by its agent also lists **プロセスごとの読み書き（自分のプロセス）**: the user's own processes that read or wrote the disks in the last round, by bytes per second (`proc_pid_rusage` on a Mac, `/proc/<pid>/io` on Linux; another user's processes need root).

Each host keeps its last 1,200 rounds (an hour at the open interval) while the app runs, so the charts are filled when a window opens, and its history buckets for the long ranges on disk (below). While a host's window is visible (not closed, minimised or fully covered), that host runs at the open interval with the detail probes; the other hosts keep their own pace:

- A server read by its agent: the round's request asks for the processes by CPU and by memory with their command lines, the disks' rates, the GPUs, the sensors and the user's processes' disk traffic; the agent reads them in its own process and answers on the channel it already has. While only the popover is open it asks for the busiest three processes, the disks' rates and the GPUs.
- A server read by MachineStatus: the round's command also lists the processes with their command lines, by CPU and by memory. It runs in the same ssh exec channel as MachineStatus's monitor script, after a marker line that keeps MachineStatus's input unchanged, so no extra ssh process starts. While only the popover is open the command lists just the busiest processes with their command lines, for the column's names. Either way it reads the disks' counters (`/proc/diskstats` on Linux, `ioreg -c IOBlockStorageDriver` on a Mac) and a Mac's GPU (`ioreg -c IOAccelerator`); the first probe of a connection also reads a Mac's performance levels (`sysctl hw.perflevelN`) and the interface and address the server routes through (`ip route`/`ip addr` on Linux, `route get default` and `ipconfig getifaddr` on a Mac). None of it needs root.
- This Mac: the popover lists only the user's own processes, read from libproc (macOS hides other users' processes from unprivileged apps). The detail window shows every process by running setuid-root `/bin/ps` at most every 5 seconds, and only while it is visible.

What Stats shows and FleetBar leaves out: CPU frequency and a Mac's temperatures (they need private interfaces, IOReport and the SMC, which FleetBar does not use rather than show guesses; a Linux server's hwmon temperatures need neither), the public address (a third-party service), other users' per-process disk figures and per-process network figures (macOS and Linux give another user's to root only, and per-process network needs `nettop` or a private framework), fans, Bluetooth and the clock.

The screenshots come from `FleetBar --render-screenshots docs/screenshots`, which draws the views off screen with made-up hosts and addresses from the documentation ranges.

### This Mac's connection

FleetBar reads This Mac in its own process, so This Mac's rounds never fail; what fails is the Mac's own way out (Wi-Fi gone, the line down). Its 接続の履歴 shows that from two things FleetBar has anyway, without any traffic of its own (no ping, no HTTP probe, no lookups):

- **The network path macOS reports.** One `NWPathMonitor` runs for the app's lifetime on its own utility queue. macOS calls it at launch and then whenever anything about the path changes, mostly with the same status and kind of interface (a route, DNS, another interface: 7 to 11 times in 2 to 4 minutes on the Mac it was measured on); those calls end on that queue, so the app wakes only when the status or the kind of interface changes, and nothing polls. FleetBar keeps the path's status (`satisfied`, `unsatisfied`, `requiresConnection`) and the kind of interface (Wi-Fi, wired, cellular, other) with the time of each change. It never reads the network's name (the SSID, which would need Location permission), an address or an interface's name.
- **The rounds to the servers.** In each of This Mac's rounds, the servers' latest rounds since the path last changed or the Mac woke tell whether anything got out.

Each of This Mac's rounds gets a cell:

| Cell | When |
| --- | --- |
| green | the path held since the round before and at least one server answered |
| red | the path was gone (or went for a moment since the round before), or it was there and no server answered |
| grey | no data: the Mac asleep, FleetBar not running, macOS has not reported a path yet, or no server has finished a round since the Mac woke or the path changed |

With no servers in hosts.json the path alone decides. The weakness: FleetBar cannot tell This Mac's line from the servers', so when every server is down at once This Mac shows red too, as the cells' help says. When the path comes back the servers get a round at once (at most once every 10 s), so a server waiting out its back-off does not keep This Mac red.

The cells show wherever a server's do: in the popover's network row (the last 90 rounds) and in the detail window's network pane over every range; over 24時間 and 7日 they come from the history buckets, where a stretch with any round down is red. Under them This Mac's pane lists **経路の変化**: the path now and its latest changes, newest first (the time, from → to), at most 20 and a day's worth. The list is kept in memory and starts again with FleetBar; the cells are kept in the history (`ln` in a bucket), and history written before it reads as grey for those times.

`fleetbar status --json` gives This Mac's `connectivity`: the path's status, the kind of interface, when it last changed and the verdict of its last round (`up`, `down` or `unknown`); see [docs/agents.md](docs/agents.md). It is not in the fleet line FleetBar sends to the servers.

![This Mac's network pane: a few seconds without Wi-Fi ten minutes ago, and the path's changes (sample data)](docs/screenshots/detail-network-this-mac.png)

The same pane over 24 hours, with the nights it slept and half an hour no server answered: [detail-network-this-mac-day.png](docs/screenshots/detail-network-this-mac-day.png).

### History on disk

The rounds that run anyway also fill each host's history: a bucket per minute, kept for 24 hours, and a bucket per ten minutes, kept for 7 days. A bucket holds the mean, least, most and count of every series a chart draws (CPU and its parts, the load averages, memory used and swap, network, disk reads and writes, the GPU, round trips, the sensors and This Mac's way out) and how many rounds the host answered. A bucket closes on the first round after its end, so no timer is added and nothing wakes for it; the disks, the GPU and the sensors have values only where a popover or detail window was open, as they are read only then. Each round also records how long after the host's previous round it came (within one run of FleetBar, up to 15 minutes), so a minute without a bucket is not taken for a gap when FleetBar watched the host all along and only read it less often (a longer closed interval, Low Power Mode); after a sleep, a quit or a relaunch the next round has no such spacing and the stretch before it is a gap.

The buckets live in `~/Library/Application Support/FleetBar/history/v1/`, a folder per host (This Mac's is `local`; a server's is named after its ssh destination, so renaming a host in hosts.json keeps its history and removing it deletes it; a hosts.json that is missing, even for a moment while an editor saves it, deletes nothing), as plain text: one line per bucket appended as it closes, one file per tier and UTC day (`1m-20261201.tsv`, `10m-20261201.tsv`), 0600 in 0700 folders. Append-only files rather than SQLite: a write is one short line at the end of a file with nothing rewritten and no journal, a line cut short by a crash is skipped when read, a bucket that arrives later (a server's recorder) is just another line, read back as a bucket of its own beside FleetBar's, and keeping a day or a week is deleting a day's file. The app reads the files at launch, off the main thread, and writes on a utility queue.

Measured over a simulated week of rounds for three hosts (a release build): with the popover closed (rounds every 30 s) each host writes 60 times an hour, about 24 KB an hour, at 78 µs of CPU per write; with a detail window open all the time (every 3 s, with the GPU, the disks and eight sensors) about 41 KB an hour at 95 µs. After a week the folder holds 2.9 MB for the three hosts (4.7 MB with the windows always open), and reading a host's history at launch takes 40–80 ms. `--check-windows` reads the history without writing to it, and `--bench` writes to a folder of its own that it removes.

The history stays on this Mac: it is not in the repository, in the snapshot `fleetbar` reads, or in anything FleetBar sends to the servers.

### What a remote host needs

FleetBar keeps no keys or passwords. It runs `/usr/bin/ssh <alias> <command>` with your `~/.ssh/config`, so keys, users, ports, ProxyJump and Tailscale names all apply. It adds:

```
-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=2
-o ControlMaster=auto -o ControlPath=~/Library/Caches/FleetBar/cm-%C -o ControlPersist=300
-o LogLevel=ERROR -- <alias>
```

`BatchMode` means no prompts: the key must be usable without typing a passphrase (an agent, the macOS keychain, or an unencrypted key), and the host key must already be in `known_hosts`. FleetBar never relaxes host key checking, so an unknown or changed key fails the round. Check an alias with `ssh -o BatchMode=yes <alias> true`.

The server needs a POSIX `/bin/sh`. The agent needs nothing else: FleetBar puts its one file, `~/.local/bin/fleetbar-agent`, there itself (a static Linux binary for x86_64 or aarch64, or an arm64 Mac binary). Without the agent, Linux is read from `/proc`, macOS with its own tools (`ps`, `vm_stat`, `netstat`, `sysctl`, `df`). Every command is wrapped as `/bin/sh -c '…'`, so any login shell works.

## The servers' agent: `fleetbar-agent`

FleetBar reads each server through a small native program of its own, started on demand over the server's existing SSH master connection:

```sh
ssh <alias> /bin/sh -c 'exec "$HOME/.local/bin/fleetbar-agent" stream'
```

- **Lifetime.** The agent lives exactly as long as that channel: it reads requests from its standard input and exits at its end, when FleetBar quits, the host is removed or the connection drops. It opens no port and needs no root or sudo; the only service on the server is the recorder below, a user service FleetBar installs while its setting is on.
- **The protocol** is a fixed line of a few tokens each way. FleetBar writes one request per round, `round <id> detail=<0|1> probes=<procs,disk,gpu,sensors,procio>|-`, and the agent answers with one line of compact JSON (`{"id":…,"round":{…}}`), after a hello line with its name, version, protocol, kernel and architecture. When a stream connects, and every hour after, FleetBar also asks `history <id> since=<seconds>` for what the recorder kept (below). The agent reads only that exact form (ASCII, at most 128 bytes, the tokens in order, each probe once) and refuses anything else with an error line; it never runs a command or shell text it is sent. It has no timer of its own: FleetBar asks for every round, so FleetBar's pacing (the open and closed intervals, Low Power Mode, the back-off, a Mac asleep) is still the only one, and the agent waits blocked on its input in between.
- **What it reads.** On Linux everything comes from `/proc`, `/sys` and `/etc` in its own process, without starting a program: CPU, per-core use, memory, swap, load, uptime, network, the filesystems' space (`statvfs`, network mounts left out), the disks' rates (`/proc/diskstats`), processes by CPU since the last round (not `ps`'s lifetime average) and by memory, named from their command lines, the interface of the default route. A detail window adds hwmon temperatures and the user's own processes' disk traffic (`/proc/<pid>/io`); `nvidia-smi` runs only on a host with the NVIDIA driver loaded, and only for a visible view. On a Mac the agent is This Mac's own sampler (`LocalHostSampler`), so a Mac server reads as This Mac does: its own processes in the popover, every user's (from `/bin/ps`, at most every 5 s) in a detail window, the GPU from IOKit, the user's processes' disk traffic from `proc_pid_rusage`.
- **Version and install.** On connecting FleetBar reads the hello. When the agent is missing, reports another version, or reports this version but its file's SHA-256 differs from this build's copy (another build), FleetBar installs its own: `uname -sm` picks the file, it is written to `~/.local/bin/.fleetbar-agent.partial.<token>` (a name of this install's own, so two installs at once, such as the app and a `--check-windows` run beside it, never check or move each other's copy), its SHA-256 is checked with `sha256sum` (or `shasum -a 256`), and only then is it renamed to `~/.local/bin/fleetbar-agent`. A failed or mismatched copy is removed, and one left by an install that died on the way goes with the next install after an hour. Nothing else on the server is touched, except what the next two points add.
- **The fleet for the servers' own agents** (the setting **サーバーのエージェントにも fleetbar を使わせる**, on by default). With each round FleetBar writes one more line before the request, `fleet {…}`: every host's latest reading cut to what placement needs (name, kind, reachable, sampledAt, CPU, cores, load, memory total/available/swap/pressure, disks' mount/total/free, network rates, headroom; no process list, no address, no ssh destination), at most 64 KiB, versioned and read strictly. It gets no reply unless refused, so a round still costs one request and one reply and no wake-up of its own. The agent keeps the latest one and serves it to `fleetbar` on its host on a socket only the user can reach (`~/.cache/fleetbar/fleetbar.sock`, 0700/0600, the peer's uid checked); no port is opened and nothing reaches the Mac except over the channel FleetBar opened. On the stream's first round FleetBar also links `~/.local/bin/fleetbar` to the agent and copies the bundle's `skills/fleetbar` into `~/.agents/skills/fleetbar` and `~/.claude/skills/fleetbar`, each file checked against this build's SHA-256 as the agent is; a `fleetbar` or skill folder that is not FleetBar's is left alone. The settings and the Mac's `fleetbar doctor` show each server's fleetbar and skill versions. See [docs/agents.md](docs/agents.md#on-a-server).
- **The recorder while the Mac is away** (the setting **Mac が寝ている間もサーバーで記録する**, on by default). FleetBar's history has gaps while the Mac sleeps or FleetBar is not running; on each server read by its agent FleetBar therefore runs `fleetbar-agent record` as a user service: on Linux a systemd user unit, `~/.config/systemd/user/fleetbar-recorder.service` (`Restart=on-failure`, `Nice=19`, `IOSchedulingClass=idle`, `MemoryMax=64M`, `RestrictAddressFamilies=AF_UNIX`, `NoNewPrivileges=yes`; it runs without a login session where the user lingers), on a Mac a LaunchAgent, `~/Library/LaunchAgents/local.fleetbar.recorder.plist` (`RunAtLoad`, `KeepAlive`, `ProcessType` `Background`, `LowPriorityIO`, `Nice` 19). Neither file depends on the host, so FleetBar knows its SHA-256: it uploads it under a temporary name, checks it, moves it into place and starts the service, once per connection, and restarts a recorder that still runs an agent it replaced. No port, no root.
  - **What it records.** Every ten minutes, on a timer with a generous leeway so the system can fold its wake-up into others: CPU and its parts, the network's and the disks' bytes from the kernel's cumulative counters (each interval's exact average, so a bucket's least and most are its mean; a Mac's 32-bit CPU ticks are taken modulo 2³² and its interfaces read 64 bits wide; after a boot, or an interval over 15 minutes, no averages are made up), and load, memory and swap as they are at that moment, in the ten-minute buckets' own format. No process lists. The buckets stay in memory and are appended once an hour, on SIGTERM or SIGINT (a stop, a restart, a shutdown) and when FleetBar asks, to `~/.local/state/fleetbar/history` on Linux or `~/Library/Application Support/fleetbar-agent/history` on a Mac (0600 files in 0700 folders), kept about 8 days.
  - **Backfill.** When a stream connects (FleetBar launched, the Mac woke, the connection came back), once the ten minutes it came back in are over (so a gap's last edge fills within about 11 minutes) and every hour after, FleetBar asks for the recorder's buckets after the newest of them it has. The agent first asks the recorder to write what it holds, over the recorder's own socket (`recorder.sock` next to its history, 0600 in a 0700 folder, the peer's uid checked): unlike a signal it answers once the buckets are written, and it cannot reach another process if the recorder is gone. FleetBar installs or restarts the service only after that, so a restart never drops buckets it has not fetched. The answer is bounded (eight days, 1,152 buckets, 2 MiB) and read strictly (the recorder's finished ten-minute buckets only). FleetBar keeps them beside its own, in its history on disk, and the charts draw each stretch from whichever watched it: over 24時間 a recorder's ten minutes fill exactly the minutes FleetBar has no answered round in (a gap's partial ten minutes at either end included), drawn as dashed ten-minute steps whose read-out says サーバーの記録（10分の平均）; over 7日 a ten-minute bucket FleetBar watched for less than nine of its minutes gives way to the recorder's when that covers more. A stretch the recorder did not see either (the server down or the service off) stays データなし. FleetBar notes when it pauses (sleep, displays asleep, the session away), so even a short sleep is a gap the recorder can fill rather than a stretch taken for watched.
  - **Cost.** Measured over an hour at the ten-minute interval: the VM's recorder used 5.9 ms of CPU (its cgroup's `CPUUsageNSec`) and woke 8 times (6 readings and FleetBar's 2 fetches), the Mac mini's 20–30 ms with 1 idle wake-up (macOS folded the rest into other wake-ups); 12.6 MB and 8.6 MB resident (the Mac's footprint 2.6 MB); each writes about 425 bytes a reading, some 60 KB a day and under 0.5 MB for the eight days it keeps. A fetch on connect took FleetBar 16–60 ms there and back for a bucket or two; on the servers a week's request, process start included, took 2–3 ms (VM) and 13–22 ms (Mac mini).
  - **Off.** Unticking the setting stops the service and removes its file, the recorder's history and its socket. The settings show each server's recorder (記録中 with its version and the age of its newest bucket, 止まっています, オフ, 失敗 and why), and so do `fleetbar doctor` on the Mac (`agent.recorder`) and on the server (`data.server.recorder`).
- **Fallback.** While the agent cannot be used (no agent for the platform, an install that failed, an agent that failed or answered wrongly) the host is read with MachineStatus's commands as before, and the agent is tried again after a delay that doubles from 2 minutes to an hour. A host that does not answer at all fails its round once, without a second try through MachineStatus.
- **Where it stands** shows in the popover's settings (**サーバーでエージェントを使う**, with each server's state: 使用中 and its version, インストール中, 失敗 and why, 未対応) and in the detail window's 取得方法. Unticking the box reads every server with MachineStatus alone.

Measured with `--bench`, each state run twice side by side, with the agents and with `--no-agent`, on an Apple silicon Mac monitoring itself, a Linux VM (16 vCPUs) and a Mac mini (macOS 26) over SSH, at the default intervals (CPU time as a share of one core; a server's figure is its sshd for the connection and everything under it, per round including the bench's one read of it per window, which shows most in the closed state's five rounds):

| State | Path | FleetBar | Its children | ssh masters | Processes started | Wake-ups/s | Linux VM per round | Mac mini per round |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Popover closed, 180 s | agent | 0.004% | 0.000% | 0.002% | 0 | 0.07 | 4.0 ms | 8.3 ms |
| | commands | 0.017% | 0.020% | 0.005% | 10 | 0.07 | 46.0 ms | 104.9 ms |
| Popover open, 90 s | agent | 0.129% | 0.000% | 0.010% | 0 | 0.82 | 5.6 ms | 7.5 ms |
| | commands | 0.289% | 0.216% | 0.052% | 51 | 0.77 | 58.5 ms | 58.2 ms |
| Detail window of the Linux VM, 90 s | agent | 0.028% | 0.000% | 0.014% | 0 | 0.28 | 11.9 ms | |
| | commands | 0.151% | 0.160% | 0.036% | 27 | 0.34 | 77.6 ms | |
| Detail window of the Mac mini, 90 s | agent | 0.032% | 0.000% | 0.014% | 0 | 0.33 | | 40.0 ms |
| | commands | 0.251% | 0.185% | 0.061% | 27 | 0.33 | | 74.0 ms |

On the Mac the agents took FleetBar and its ssh from 0.042% to 0.006% closed and from 0.56% to 0.14% open; on the servers they cut each round's CPU by a factor of 6 to 12 (the Mac mini's detail window by half: it still runs `/bin/ps` every 5 s for every user's processes, as This Mac does). The agent itself, measured from its own rusage, spends about 1 ms on a closed round and 5–7 ms on an open or detail one on the VM, most of it reading `/proc/<pid>/stat` for its 300 processes.

`scripts/build-agents.sh` builds the agents and `scripts/make-app.sh` puts them in the app's `Contents/Resources/agents`. The Linux agents are static musl binaries cross-compiled on the Mac with the Swift Static Linux SDK, which needs the swift.org toolchain of the same version (Xcode's cannot use it); the script's header has the two commands that install them for the current user. They are built with `--build-system native`: SwiftBuild, the default, linked the Mac-only dependencies (MachineStatus, Foundation and ICU) into the Linux binary too, 57 MB instead of 12.

## For agents: `fleetbar`

```sh
scripts/install-cli.sh                 # ~/.local/bin/fleetbar -> build/FleetBar.app/Contents/Helpers/fleetbar
fleetbar doctor                        # is the app answering, are the hosts, is anything missing
fleetbar pick --cores 4 --memory 8G    # the host with the most headroom that fits (data.best); exit 4 if none
fleetbar status                        # every host: freshness, CPU, load, memory, disks, headroom
fleetbar hosts                         # the names --host, --only and --exclude take
```

`fleetbar` is how an agent (Claude Code, Codex, an Orca worker, a script) decides where to run work. It reads the running app's snapshot over a Unix domain socket only the user can reach (`~/Library/Application Support/FleetBar/fleetbar.sock`), in a few milliseconds and without sampling anything: each host comes with when it was read and how (this Mac's kernel, FleetBar's agent, MachineStatus). `--refresh` asks the app for a round now (at most one per host every 5 s), `--procs` adds the busiest processes, and a host older than `--max-age` (120 s) is marked stale. When the app is not running, `fleetbar` samples every host once itself and says so (`"source": "oneshot"`). `pick` ranks the reachable, fresh hosts by free cores (logical CPUs less the 1-minute load) and available memory and checks `--cores`, `--memory` and `--disk`. Every command is read-only: there is no auth and no write path. [docs/agents.md](docs/agents.md) is the guide: the rules, every field and its unit, examples.

The same `fleetbar` runs on each server FleetBar reads (its agent answers by that name, `~/.local/bin/fleetbar`, installed by FleetBar), so an agent there, such as Codex on a VM, can ask "which machine has room?" too: the other hosts come from the snapshot the Mac sends down the agent's channel with each round (`"source": "fleet"`), the server itself from its own reading there and then (`"source": "self"`). While the Mac is asleep, away or FleetBar has quit, the answer holds the server alone with the warning `MAC_NOT_CONNECTED`; the server never reaches the Mac, and no port is opened ([On a server](docs/agents.md#on-a-server)).

- **The skill.** [`skills/fleetbar/SKILL.md`](skills/fleetbar/SKILL.md) is an [Agent Skill](https://agentskills.io/specification) that tells an agent when and how to use `fleetbar`: check it is installed, run `doctor` first, pick, read `data.best`, fall back on exit 4, and what not to do; [`references/schema.md`](skills/fleetbar/references/schema.md) lists every field. Link it where agents look for skills: `ln -s "$PWD/skills/fleetbar" ~/.agents/skills/fleetbar` (Codex reads that folder) and `ln -s ../../.agents/skills/fleetbar ~/.claude/skills/fleetbar` (Claude Code).
- **Self-description.** `fleetbar --help` and `fleetbar <command> --help` are short: the flags, the exit codes and examples to copy. `fleetbar --schema` prints the command tree as JSON (each command's parameters, its exit codes with `retryable` and side effects, and the JSON Schema of its `data`); `fleetbar <command> --schema` prints one. `fleetbar --version` prints the version.
- **Conventions.** It follows Level 1 of the [CLI Agent Spec requirements](https://cli-agent-spec.github.io/requirements/), as its [implementation guide](https://cli-agent-spec.github.io/IMPLEMENTING/) lays them out: data on stdout and everything else on stderr, JSON when stdout is not a terminal, one envelope, stable error codes, distinct exit codes, strict arguments, no prompts. Where it differs: keys are camelCase, as the snapshot already was, rather than snake_case.

It is a CLI rather than an MCP server because every agent that would use it has a shell, and a CLI needs no server per session and no setup per client. An MCP server could wrap the same socket later for a client without a shell: it is a one-line JSON request and a one-line JSON answer.

### The JSON policy

- **Streams.** stdout carries data only: one JSON document per call when stdout is not a terminal (or `CI` or `NO_COLOR` is set), the table for a person otherwise. `--format json|table` overrides, `--json` is `--format json`. Warnings, the one-line error and, in JSON mode, `--help`'s text go to stderr. It never prompts, pages or colours.
- **The envelope.** Every answer, success or failure, has the same five keys. Success: `ok` true, the command's `data`, `error` null.

  ```json
  {"ok":true,"data":{…},"error":null,"warnings":[],"meta":{"tool":"fleetbar","version":"0.1.0","schemaVersion":1,"command":"hosts","exitCode":0,"durationMs":1}}
  ```

  An error: `ok` false and `error` with a stable `code`, a `message`, `retryable`, `retryAfterMs` when a retry can help, and a `hint` saying what to do; an argument error adds `"phase":"validation"`. `data` is null, except where it still helps: `pick` keeps its candidates when none fits, and `doctor` always gives its report. The same message goes to stderr on one line.

  ```json
  {"ok":false,"data":null,"error":{"code":"HOST_NOT_FOUND","message":"No host is named \"gpu-box\".","retryable":false,"hint":"`fleetbar hosts` lists the names: This Mac, Build VM, Studio Mac, Old VM."},"warnings":[],"meta":{"tool":"fleetbar","version":"0.1.0","schemaVersion":1,"command":"status","exitCode":5,"durationMs":0}}
  ```

- **Exit codes.** 0 success; 1 general error; 2 bad arguments (nothing ran); 4 precondition: no host fits (`pick`, retryable after 30 s) or setup is missing (`doctor`); 5 unknown host; 10 timeout; 12 unavailable: the app or every host is not answering. `error.code` names the cause within each; branch on those, never on the message.
- **Versioning.** `meta.schemaVersion` (1) changes only when a field changes meaning or goes away; new fields may appear.

One example per command family (made-up hosts, `data` cut down with jq):

```console
$ fleetbar status --host build-vm | jq -c '.data.hosts[0] | {name, ssh, source, stale, ageSeconds, headroom}'
{"name":"Build VM","ssh":"build-vm","source":"agent","stale":false,"ageSeconds":10,"headroom":{"availableMemoryBytes":57982058496,"busy":false,"freeCores":15.5}}
$ fleetbar pick --cores 4 --memory 8G | jq -c '.data.best | {name, ssh, rank, headroom}'
{"name":"Build VM","ssh":"build-vm","rank":1,"headroom":{"availableMemoryBytes":57982058496,"busy":false,"freeCores":15.5}}
$ fleetbar pick --cores 32 | jq -c '{exitCode: .meta.exitCode, best: .data.best, error}'
{"exitCode":4,"best":null,"error":{"code":"NO_HOST_FITS","hint":"Wait and try again, ask for less, or run the work where `data.candidates[0]` has the most room.","message":"No host fits with 32 free cores right now.","retryAfterMs":30000,"retryable":true}}
$ fleetbar hosts | jq -c '.data.hosts[1]'
{"agent":{"state":"inUse","version":"1.0.0"},"kind":"linux","name":"Build VM","reachable":true,"source":"agent","ssh":"build-vm"}
$ fleetbar doctor | jq -c '{healthy: .data.healthy, problems: .data.problems}'
{"healthy":false,"problems":[{"code":"HOST_UNREACHABLE","hint":"Check `ssh old-vm true`; FleetBar keeps trying.","message":"Old VM did not answer its latest round.","severity":"error"}]}
$ fleetbar pick --mem 8G | jq -c '.error'
{"code":"UNKNOWN_FLAG","hint":"`fleetbar pick --help` lists its flags.","message":"pick has no flag --mem.","phase":"validation","retryable":false}
```

## Measuring: `--bench`

```sh
.build/release/FleetBar --bench closed 90
.build/release/FleetBar --bench open 90
.build/release/FleetBar --bench detail 90 --host "This Mac"
```

runs the app's own model and host loops without the UI, with the popover held open or closed, or one host's detail window held visible, for the given number of seconds (after a warm-up round on every host), then prints FleetBar's own CPU time, the CPU time of the children it reaped (the ssh processes for the servers), how many processes it started and its wake-ups per second, all from `proc_pid_rusage` of itself. Children still running when the window starts (the agents' ssh) are subtracted, as their whole life is counted when they are reaped at the end. The bench keeps SSH master connections of its own (under `/tmp/fleetbar-bench-<pid>`, removed at the end), so the running app's rounds count neither here nor on the servers; it reports those masters' CPU and wake-ups, and each server's CPU for the connection over the window: the sshd process serving it and everything under it (the agent, or each round's shell and commands), read before and after with `fleetbar-agent sshd-usage`. `--no-agent` reads the servers with MachineStatus's commands only, to compare the two paths; the agent still has to be installed for the servers' figures. It uses the hosts in hosts.json and the app's interval settings, and changes nothing. Drawing the popover is not included. `swift scripts/rusage.swift PID SECONDS` measures another process the same way, such as the running app or Stats.

## Checking the real windows: `--check-windows`

```sh
.build/release/FleetBar --check-windows /tmp/fleetbar-check
```

starts the menu bar app, opens its own popover (logging where each module's title sits in every column, and failing when a row's titles are more than a point apart), then a detail window for one host of each kind (this Mac, a Linux server, a Mac over SSH) and turns every window to each of its panes, giving each pane two rounds so its charts and tables update, then to the CPU pane over 24時間 and 7日. It logs each window's frame, its hosting view's fitting size, the height its content needs and the screen's visible frame, and each pane's height and pages. It writes PNGs of the popover and of every pane as drawn, page by page where a pane is taller than its window (`detail/HOST-PANE-light-1.png`, …, and `detail/HOST-cpu-day-…` and `detail/HOST-cpu-week-…` for the long ranges), in light and dark appearance, and exits 1 when a window is collapsed (clearly shorter than its content needs while the screen has room) or a pane shows no data, 2 when a window does not open, or 4 when a window hangs the app: a watchdog on another queue gives each step 20 seconds, then samples the process into `hang-sample.txt` next to the PNGs. A run takes about 115 seconds with the windows on screen, and the app comes to the front for the detail windows; `--popover-only` checks only the popover, in about 12 seconds, and `--pane MODULE` (`cpu`, `gpu`, `memory`, `disk`, `network`, `sensors`, `battery`) only that pane, at the window's range and then over 24時間 and 7日 (`detail/HOST-MODULE-day-…`, `detail/HOST-MODULE-week-…`). The PNGs show your real hosts and figures, so write them outside the repository. A capture draws the windows' own views, so it needs no Screen Recording permission; the popover's material, which the window server draws, comes out as the plain window background.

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
- A server read by its agent costs one request line and one reply line per round on a channel that stays open: no process starts for a round, on the Mac or on the server, and between rounds the agent and its ssh wait blocked on their input. One SSH master connection per host is shared by the agent and the fallback's rounds, so nothing needs a TCP or SSH handshake after the first.
- A server read by MachineStatus costs one multiplexed ssh channel per round, and on the server a shell with its commands (`ps`, `df`, …); the master connection closes 5 minutes after its last use.
- Every command runs at utility QoS with a 10 s limit; on timeout its whole process group is terminated. No thread blocks while a command runs.
- The menu bar label depends only on the icon state, which is set only when the symbol changes; nothing animates. The columns, their charts and process lists are published to the popover only while it is open, and a host's history to its detail window only while that window is visible; charts take at most 300 points (340 marks over 24時間 and 7日, where a day's 1,440 minutes one by one took 29 ms to draw at every redraw, 75 ms with three series, and five-minute groups take 8 ms and 17 ms). The popover's small charts and gauges are drawn with Canvas.
- The disks, the battery, the GPU and the interface are read only in rounds of an open popover or detail window, so a closed popover reads exactly what it read before.
- The snapshot socket for `fleetbar` costs nothing while nobody asks: its listener is a dispatch source that wakes the app only for a connection, it answers from what the app already holds, and nothing is written to disk for it. Only `--refresh` and `--procs` run a round, at most one per host every 5 s.
- The servers' share of the fleet rides on the rounds that run anyway: the `fleet` line goes in the same write as the round's request and gets no reply, so nothing new runs or wakes while the popover is closed. On a server the agent's socket waits on a dispatch source (no timer), and only `fleetbar --refresh` there sends FleetBar a request of its own, at most once every 5 s. Measured with `--bench`, sharing off and on side by side: FleetBar's CPU rose by about 0.2–0.5 ms per server round (0.012% → 0.016% of one core closed, 0.269% → 0.286% open), with the same 0.07 wake-ups a second closed; reading a line of three hosts (2.2 KB) costs the agent 0.26 ms on the Linux VM and 0.13 ms on the Mac (1,000 lines timed), within the rounds' noise on the servers. fleetbar there answers in 110–145 ms (the VM and the Mac mini), 100 ms of it the gap between its own two readings of the host.
- The history (see "History on disk") is filled by the rounds that run anyway and written when a bucket closes: one append of a few hundred bytes a minute for each host, on a utility queue, about 80 µs of CPU each. Measured with `--bench` side by side with the build before it (`7bfd93a`), two runs of 90 s per state: closed 0.010% and 0.004% before, 0.015% and 0.009% after, the difference being the history's first writes into the bench's empty folder (4.0 and 1.7 ms: creating the host's folder and day files); open 0.318% and 0.300% before, 0.353% and 0.287% after, within the runs' noise; interrupt wake-ups 0.09/s closed either way.
- This Mac's connection (see "This Mac's connection") adds the `NWPathMonitor` and, in This Mac's round, a verdict from what the servers' rounds left: no timer, process or traffic. In a process of its own the monitor used 1–2 ms of CPU over 3 minutes and 0.02–0.07 interrupt wake-ups a second, rising with the calls macOS made (2 and 7 in those runs); the same process without it had none. A call that changes neither the status nor the kind of interface ends on the monitor's queue and does not wake the main thread. Measured with `--bench` side by side with the build before it (`2b5bab0`), closed for 300 s (the rounds and the history; the bench runs no monitor): 0.010% and 0.009% of one core, 0.08 interrupt wake-ups a second each. The app itself, measured from outside with `scripts/rusage.swift` on AC with the popover closed (90–180 s a run, the build before swapped for this one within a second), differed more between runs of one build than between the builds, so no difference could be measured: the build before used 0.020%, 0.030%, 0.029% and 0.108% with 0.11–0.37 interrupt wake-ups a second; this one 0.050%, 0.098%, 0.049% and 0.012% with 0.07–0.33, and, once the calls that change nothing stopped waking the main thread, 0.051% and 0.095% with 0.36 and 0.45. Three runs were left out: the popover opened during two, and the Mac went onto battery during one.
- No telemetry, analytics or network access other than the ssh connections above.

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

- `Sources/FleetBarAgentKit` — the agent's protocol and its Linux reader (`LinuxSampler`, the /proc parsers), and everything the `fleetbar` CLI shares between the Mac and the servers: the snapshot (`FleetSnapshot`), `Placement` for `pick`, `FleetCLI` with its argument parser, `--help` and `--schema`, the snapshot socket's server and client, the fleet line (`FleetLine`, `AgentEvent`) and the server's side (`AgentFleet`, `ServerBackend`); no dependency beyond FoundationEssentials, so it builds for Linux too.
- `Sources/FleetBarAgent` — the `fleetbar-agent` executable: `stream`, `version` and `sshd-usage`, and the `fleetbar` CLI when started by that name.
- `Sources/FleetBarCore` — the samplers (`LocalHostSampler`, `LiveLocalSource` and `LocalDevices` for this Mac, `AgentHostSampler` with its ssh channel and installer for the servers, `RemoteHostSampler` with MachineStatus over ssh and FleetBar's `RemoteProbe`), the ps, ioreg, diskstats, perflevel and battery parsers, the gauge, mirrored-scale and connectivity-grid math, each host's `HostHistory`, the leak check, chart scales, runners, the host list and hosts.json, the refresh policy, the icon mapping, filters, formatting, the Mac's side of `fleetbar` (`FleetCLI.Context`: the app's socket, hosts.json and `OneshotSampler`), fleetbar's install on the servers (`AgentInstaller.installCompanions`) and the `--bench` report. No UI.
- `Sources/FleetBar` — the app: `main.swift` (CLI or app), the main-actor model that paces each host's loop, the bench, system event observers, the SwiftUI views (`Stats/` holds the Stats-style parts, palette, charts and portals; `Detail/` the detail window), the screenshot renderer and the check of the real windows (`--check-windows`).
- `Tests/FleetBarCoreTests` — Swift Testing tests, including an end-to-end round on this Mac and the agent's install and fallback against a made-up host.
- `Tests/FleetBarAgentKitTests` — the protocol (and the lines it refuses), the Linux reader on fixtures, the fleet line, and `fleetbar` on a server against a socket of its own.
- `Tests/FleetBarTests` — tests of the app's views that need a window, such as the detail window's observer surviving the switch from "loading" to the pane.
- `Vendor/Rayon` — Rayon at a pinned commit; only `Foundation/MachineStatus` is used, for the servers. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- `scripts` — `make-app.sh` builds the app bundle, `build-agents.sh` the agents, `install-cli.sh` links `fleetbar` into ~/.local/bin; `rusage.swift` measures a running process.
- `Sources/FleetBarCLI` — the `fleetbar` executable agents run on the Mac, without the app's UI (`Contents/Helpers/fleetbar` in the bundle); `FleetCLI`, its argument parser and its `--help` and `--schema` live in FleetBarAgentKit.
- `docs/agents.md` — the guide to `fleetbar` (status, pick, hosts, doctor), its envelope and exit codes, and the JSON schema.
- `skills/fleetbar` — the Agent Skill for `fleetbar`, with the full field reference in `references/schema.md`.
