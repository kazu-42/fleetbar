import AppKit
import FleetBarAgentKit
import FleetBarCore
import SwiftUI

/// `FleetBar --render-screenshots DIR`: draws the popover's cards and every
/// section of the detail window off screen into PNG files, with made-up
/// sample hosts, so the views can be looked at (and documented) without
/// clicking the menu bar and without real host names.
@MainActor
enum Screenshots {
    static func render(to directory: URL) -> Int32 {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("FleetBar: \(error.localizedDescription)\n".utf8))
            return 1
        }
        let now = Date(timeIntervalSinceReferenceDate: 815_000_000)
        let mac = SampleHost.thisMac(now: now)
        let server = SampleHost.linuxServer(now: now)
        let studio = SampleHost.macOverSSH(now: now)

        // The popover as it opens, with the settings behind the gear. The
        // columns are laid out at their full height: a scrolling column
        // learns its height only after the first layout, which is the one
        // drawn here.
        let cards = [mac.card, server.card, studio.card]
        let overview = VStack(alignment: .leading, spacing: 0) {
            PopoverHeader(showSettings: .constant(false))
            HostColumns(cards: cards, scrolls: false)
        }
        .padding(4)
        let overviewWidth = CGFloat(cards.count) * (StatsMetrics.popupWidth + 1) - 1 + 8
        var written = [write(overview, width: overviewWidth, to: directory.appending(path: "overview.png"))]

        let modules: [(StatsModule, SampleHost)] = [
            (.cpu, mac), (.memory, mac), (.network, server), (.gpu, mac), (.disk, mac), (.sensors, server), (.battery, mac),
        ]
        for (module, host) in modules {
            let view = HostDetailView(
                detail: host.detail,
                module: .constant(module),
                range: .constant(.fifteenMinutes),
                now: now,
                scrollable: false
            )
            written.append(write(view, width: 960, to: directory.appending(path: "detail-\(module.rawValue).png")))
        }
        // The long ranges, drawn from the buckets, and This Mac's network
        // pane: its own way out and the path's changes.
        let more: [(StatsModule, SampleHost, HistoryRange, String)] = [
            (.cpu, mac, .day, "detail-cpu-day"), (.cpu, mac, .week, "detail-cpu-week"), (.network, server, .day, "detail-network-day"),
            (.network, mac, .fifteenMinutes, "detail-network-this-mac"), (.network, mac, .day, "detail-network-this-mac-day"),
        ]
        for (module, host, range, name) in more {
            let view = HostDetailView(
                detail: host.detail,
                module: .constant(module),
                range: .constant(range),
                now: now,
                scrollable: false
            )
            written.append(write(view, width: 960, to: directory.appending(path: "\(name).png")))
        }
        for path in written.compactMap(\.self) {
            print(path)
        }
        return written.contains(nil) ? 1 : 0
    }

    /// Lays `view` out at `width` and its own height and writes it at twice
    /// the size, as on a Retina display.
    private static func write(_ view: some View, width: CGFloat, to url: URL) -> String? {
        let hosting = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        hosting.appearance = NSAppearance(named: .aqua)
        hosting.frame = CGRect(x: 0, y: 0, width: width, height: 100)
        let height = ceil(hosting.fittingSize.height)
        // Tables draw their rows only inside a window; this one is never
        // put on screen.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        hosting.frame = CGRect(x: 0, y: 0, width: width, height: height)
        hosting.layoutSubtreeIfNeeded()
        // Let SwiftUI hand the tables their rows.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(width * 2),
            pixelsHigh: Int(height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        bitmap.size = hosting.bounds.size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return nil }
        do {
            try data.write(to: url)
            return url.path
        } catch {
            FileHandle.standardError.write(Data("FleetBar: \(url.path): \(error.localizedDescription)\n".utf8))
            return nil
        }
    }
}

/// A made-up host with an hour of history.
struct SampleHost {
    var card: HostCard
    var detail: HostDetail

    /// A deterministic wobble, so the pictures do not change between runs.
    private struct Wobble {
        var state: UInt64

        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
    }

    static func thisMac(now: Date) -> SampleHost {
        let gib = 1_073_741_824.0
        let host = HostEntry.thisMac
        let processes = [
            ("Music", 18.2, 0.8 * gib), ("swift-frontend", 96.0, 1.4 * gib), ("Safari", 12.5, 1.9 * gib),
            ("WindowServer", 9.8, 0.6 * gib), ("node", 7.1, 0.9 * gib), ("Preview", 4.0, 0.4 * gib),
        ]
        return build(
            host: host, now: now, seed: 7, cores: 12, memoryTotal: 36 * gib, kernel: "Darwin",
            hostname: "example-mac.local", release: "macOS 26.1",
            processes: processes, users: ["you", "you", "you", "_windowserver", "you", "you"],
            leaking: "node",
            breakdown: { used in
                MemoryBreakdown(parts: [
                    .init(kind: .app, bytes: used * 0.62),
                    .init(kind: .wired, bytes: used * 0.16),
                    .init(kind: .compressed, bytes: used * 0.22),
                    .init(kind: .cached, bytes: 9.4 * gib),
                    .init(kind: .free, bytes: 36 * gib - used - 9.4 * gib),
                ], pressure: .normal)
            },
            gpus: [GPUReading(
                name: "Apple M4 Pro", vendor: .apple, deviceUtilization: 18, rendererUtilization: 16, tilerUtilization: 9,
                memoryUsedBytes: 1.3 * gib, memoryLimitBytes: 5.8 * gib, coreCount: 20
            )],
            disks: [DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 994 * 1e9, usedBytes: 612 * 1e9, freeBytes: 352 * 1e9)],
            interfaces: [("en0", true), ("utun4", false), ("lo0", false)],
            failures: [],
            // Wi-Fi gone for a few seconds ten minutes ago (the servers
            // missed those rounds too), then a round waiting for a server.
            offline: [200, 201],
            undecided: [199],
            pathLog: samplePathLog(now: now),
            levels: [CoreLevel(name: "Performance", logicalCores: 8), CoreLevel(name: "Efficiency", logicalCores: 4)],
            battery: BatteryReading(level: 0.82, onAC: false, isCharging: false, isCharged: false, minutesRemaining: 312, health: 91, cycles: 214),
            // Addresses from the documentation ranges (RFC 5737).
            primary: PrimaryInterface(name: "en0", isUp: true, localAddress: "192.0.2.10"),
            processIO: [
                ProcessIOUsage(pid: 1_037, command: "swift-frontend", readBytesPerSecond: 2_150_000, writeBytesPerSecond: 4_420_000),
                ProcessIOUsage(pid: 1_074, command: "Safari", readBytesPerSecond: 48_000, writeBytesPerSecond: 310_000),
                ProcessIOUsage(pid: 1_000, command: "Music", readBytesPerSecond: 126_000, writeBytesPerSecond: 0),
            ]
        )
    }

    static func linuxServer(now: Date) -> SampleHost {
        let gib = 1_073_741_824.0
        let processes = [
            ("node", 98.5, 0.42 * gib), ("postgres", 22.0, 2.4 * gib), ("python3", 14.3, 0.8 * gib),
            ("nginx", 3.5, 0.04 * gib), ("dockerd", 2.1, 0.2 * gib), ("sshd", 0.3, 0.01 * gib),
        ]
        return build(
            host: HostEntry(name: "Build VM", ssh: "build-vm"), now: now, seed: 11, cores: 8, memoryTotal: 64 * gib, kernel: "Linux",
            hostname: "build-vm", release: "Ubuntu 24.04 LTS",
            processes: processes, users: ["deploy", "postgres", "deploy", "www-data", "root", "root"],
            leaking: "python3",
            breakdown: { used in
                MemoryBreakdown(parts: [
                    .init(kind: .used, bytes: used),
                    .init(kind: .buffers, bytes: 0.4 * gib),
                    .init(kind: .cached, bytes: 21 * gib),
                    .init(kind: .available, bytes: 64 * gib - used),
                    .init(kind: .free, bytes: 64 * gib - used - 21.4 * gib),
                ])
            },
            gpus: [],
            disks: [
                DiskUsage(mountPoint: "/", sizeBytes: 207 * 1e9, usedBytes: 44 * 1e9, freeBytes: 163 * 1e9),
                DiskUsage(mountPoint: "/data", sizeBytes: 2_000 * 1e9, usedBytes: 1_430 * 1e9, freeBytes: 570 * 1e9),
            ],
            interfaces: [("ens4", true), ("docker0", false), ("tailscale0", false)],
            // Two dropped rounds 10 minutes ago (This Mac had no way out)
            // and one of its own, and a slow spell.
            failures: [200, 201, 40],
            primary: PrimaryInterface(name: "ens4", isUp: true, localAddress: "198.51.100.7"),
            temperatures: [
                TemperatureReading(chip: "k10temp", label: "Tctl", celsius: 54.25),
                TemperatureReading(chip: "k10temp", label: "Tccd1", celsius: 49.5),
                TemperatureReading(chip: "nvme", label: "Composite", celsius: 41.85),
                TemperatureReading(chip: "nvme", label: "Sensor 1", celsius: 41.85),
                TemperatureReading(chip: "nvme", label: "Sensor 2", celsius: 44.85),
            ],
            processIO: [
                ProcessIOUsage(pid: 1_074, command: "python3", readBytesPerSecond: 3_400_000, writeBytesPerSecond: 860_000),
                ProcessIOUsage(pid: 1_000, command: "node", readBytesPerSecond: 0, writeBytesPerSecond: 212_000),
            ],
            agent: .inUse(version: AgentProtocol.version)
        )
    }

    /// A Mac over SSH: no per-core figures, the GPU from ioreg.
    static func macOverSSH(now: Date) -> SampleHost {
        let gib = 1_073_741_824.0
        let processes = [
            ("ffmpeg", 182.0, 0.6 * gib), ("Xcode", 24.0, 2.8 * gib), ("mds_stores", 9.5, 0.2 * gib),
            ("Finder", 1.2, 0.3 * gib), ("sshd", 0.4, 0.01 * gib), ("launchd", 0.1, 0.02 * gib),
        ]
        return build(
            host: HostEntry(name: "Studio Mac", ssh: "studio-mac"), now: now, seed: 23, cores: 10, memoryTotal: 32 * gib, kernel: "Darwin",
            hostname: "studio-mac.local", release: "macOS 26.1",
            processes: processes, users: ["you", "you", "root", "you", "root", "root"],
            leaking: "Xcode",
            breakdown: { used in
                MemoryBreakdown(parts: [
                    .init(kind: .used, bytes: used),
                    .init(kind: .cached, bytes: 6.2 * gib),
                    .init(kind: .free, bytes: 32 * gib - used - 6.2 * gib),
                ])
            },
            gpus: [GPUReading(
                name: "Apple M4", vendor: .apple, deviceUtilization: 9, memoryUsedBytes: 0.9 * gib, memoryLimitBytes: 4.2 * gib, coreCount: 10
            )],
            disks: [DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 494 * 1e9, usedBytes: 301 * 1e9, freeBytes: 193 * 1e9)],
            interfaces: [("en0", true), ("en1", true), ("utun2", false)],
            // The rounds This Mac had no way out.
            failures: [200, 201],
            perCore: false,
            levels: [CoreLevel(name: "Performance", logicalCores: 4), CoreLevel(name: "Efficiency", logicalCores: 6)],
            primary: PrimaryInterface(name: "en0", isUp: true, localAddress: "192.0.2.24")
        )
    }

    /// This Mac's path since FleetBar started: on a dock for a while, then
    /// a few seconds without Wi-Fi ten minutes ago.
    static func samplePathLog(now: Date) -> PathLog {
        let wifi = PathState(status: .satisfied, interface: .wifi)
        let changes: [(TimeInterval, PathState)] = [
            (18_700, wifi), (7_800, PathState(status: .satisfied, interface: .wiredEthernet)), (5_100, wifi),
            (605, PathState(status: .unsatisfied, interface: nil)), (598, wifi),
        ]
        var log = PathLog()
        for (ago, state) in changes {
            log.record(state, at: now.addingTimeInterval(-ago))
        }
        return log
    }

    private static func build(
        host: HostEntry,
        now: Date,
        seed: UInt64,
        cores: Int,
        memoryTotal: Double,
        kernel: String,
        hostname: String,
        release: String,
        processes: [(String, Double, Double)],
        users: [String],
        leaking: String,
        breakdown: (Double) -> MemoryBreakdown,
        gpus: [GPUReading],
        disks: [DiskUsage],
        interfaces: [(String, Bool)],
        failures: Set<Int>,
        offline: Set<Int> = [],
        undecided: Set<Int> = [],
        pathLog: PathLog? = nil,
        perCore: Bool = true,
        levels: [CoreLevel] = [],
        battery: BatteryReading? = nil,
        primary: PrimaryInterface? = nil,
        temperatures: [TemperatureReading] = [],
        processIO: [ProcessIOUsage] = [],
        agent: AgentStatus? = nil
    ) -> SampleHost {
        var wobble = Wobble(state: seed)
        var history = HostHistory()
        let rounds = 1_200
        var reading: HostReading?
        for round in 0 ..< rounds {
            let date = now.addingTimeInterval(Double(round - rounds + 1) * 3)
            let fromEnd = rounds - 1 - round
            if failures.contains(fromEnd) {
                history.record(RoundReport(result: .empty, started: date.addingTimeInterval(-10), duration: 10))
                continue
            }
            let t = Double(round)
            let cpu = min(100, max(2, 28 + 18 * sin(t / 90) + 9 * sin(t / 17) + wobble.next() * 8))
            let used = memoryTotal * (0.42 + 0.04 * sin(t / 400)) + wobble.next() * 0.2e9
            let receive = Int(2_500_000 + 1_800_000 * sin(t / 60) + wobble.next() * 900_000 + (round % 97 < 6 ? 6_000_000 : 0))
            let transmit = Int(600_000 + 300_000 * sin(t / 45) + wobble.next() * 200_000)
            let slow = (fromEnd > 120 && fromEnd < 160) ? 1.2 : 0
            let trip = (host.isLocal ? 0.004 : 0.18) + wobble.next() * (host.isLocal ? 0.003 : 0.08) + (host.isLocal ? 0 : slow)
            let rows = processes.enumerated().map { index, entry in
                let growth = entry.0 == leaking ? Double(round) * 0.4 * 1_048_576 : wobble.next() * 3 * 1_048_576
                return ProcessUsage(
                    pid: 1_000 + index * 37,
                    command: entry.0,
                    user: users[index],
                    cpuPercent: max(0, entry.1 + (wobble.next() - 0.5) * 6),
                    residentBytes: entry.2 + growth,
                    commandLine: commandLine(for: entry.0)
                )
            }
            let table = ProcessTable(processes: rows, date: date, allUsers: true)
            reading = HostReading(
                hostname: hostname, release: release, kernel: kernel, uptimeSeconds: 3 * 86_400 + 5 * 3_600 + t * 3,
                cpuPercent: cpu, cores: cores,
                load1: cpu / 100 * Double(cores) * 0.9, load5: cpu / 100 * Double(cores) * 0.8, load15: cpu / 100 * Double(cores) * 0.7,
                memoryUsedBytes: used, memoryTotalBytes: memoryTotal,
                swapUsedBytes: 0.6 * 1_073_741_824, swapTotalBytes: 2 * 1_073_741_824,
                disks: disks, receiveBytesPerSecond: receive, transmitBytesPerSecond: transmit,
                topProcesses: Array(table.byCPU.prefix(3)), date: date,
                cpuBreakdown: CPUBreakdown(
                    user: cpu * 0.64, system: cpu * 0.27,
                    ioWait: kernel == "Linux" ? cpu * 0.09 : nil, nice: kernel == "Linux" ? 0 : nil
                ),
                coreUsage: perCore ? (0 ..< cores).map { core in min(100, max(0, cpu + 25 * sin(Double(core) * 1.7 + t / 30) + wobble.next() * 10)) } : [],
                memoryBreakdown: breakdown(used),
                interfaces: interfaces.enumerated().map { index, entry in
                    InterfaceTraffic(device: entry.0, receive: entry.1 ? receive : receive / (index * 8 + 8), transmit: entry.1 ? transmit : transmit / 6, isPhysical: entry.1)
                },
                processTable: table,
                gpus: gpus.map { gpu in
                    var gpu = gpu
                    gpu.deviceUtilization = min(100, max(0, 15 + 12 * sin(t / 50) + wobble.next() * 6))
                    return gpu
                }
            )
            let read = max(0, 1_400_000 + 1_100_000 * sin(t / 70) + wobble.next() * 500_000 + (round % 89 < 4 ? 18_000_000 : 0))
            let write = max(0, 700_000 + 500_000 * sin(t / 55) + wobble.next() * 300_000)
            reading!.coreLevels = levels
            reading!.diskIO = DiskIO(
                readBytesPerSecond: read,
                writeBytesPerSecond: write,
                totalRead: 812e9 + t * 3 * 1_400_000,
                totalWritten: 1_604e9 + t * 3 * 700_000
            )
            reading!.battery = battery
            reading!.primaryInterface = primary
            reading!.temperatures = temperatures
            reading!.processIO = processIO
            // This Mac's way out in the round: none, not known yet, or up.
            let link: Bool? = host.isLocal ? (offline.contains(fromEnd) ? false : undecided.contains(fromEnd) ? nil : true) : nil
            history.record(RoundReport(result: .reading(reading!), started: date.addingTimeInterval(-trip), duration: trip), link: link)
        }
        history.load(longHistory(
            before: now.addingTimeInterval(Double(1 - rounds) * 3),
            now: now,
            seed: seed,
            cores: cores,
            memoryTotal: memoryTotal,
            local: host.isLocal,
            linux: kernel == "Linux",
            gpu: !gpus.isEmpty
        ))
        let recent = history.samples.suffix(HostWorker.historyLength * 2).filter { $0.cpu != nil }.suffix(HostWorker.historyLength)
        let card = HostCard(
            host: host,
            reading: reading.map { reading in
                var reading = reading
                // The card's This Mac list is the user's own processes.
                if host.isLocal {
                    reading.topProcesses = reading.topProcesses.filter { $0.user == "you" }
                }
                return reading
            },
            cpuHistory: recent.compactMap(\.cpu),
            networkHistory: recent.map { NetworkPoint(receive: $0.receive ?? 0, transmit: $0.transmit ?? 0) },
            diskHistory: recent.map { DiskPoint(read: $0.diskRead, write: $0.diskWrite) },
            connectivity: host.isLocal
                ? ConnectivityGrid.cells(links: history.samples.suffix(HostWorker.connectivityLength).map(\.link), count: HostWorker.connectivityLength)
                : ConnectivityGrid.cells(history.samples.suffix(HostWorker.connectivityLength).map(\.answered), count: HostWorker.connectivityLength),
            consecutiveFailures: 0,
            lastAttempt: now,
            agentStatus: host.isLocal ? nil : (agent ?? .off)
        )
        let detail = HostDetail(
            host: host,
            reading: reading,
            history: history,
            consecutiveFailures: 0,
            lastAttempt: now,
            lastRoundTrip: history.samples.last?.roundTrip,
            agentStatus: host.isLocal ? nil : (agent ?? .off),
            pathLog: pathLog
        )
        return SampleHost(card: card, detail: detail)
    }

    /// A week of ten-minute buckets and a day of minutes before the hour of
    /// rounds, for the long ranges, with the stretches a real history has:
    /// the Mac asleep every night, a day it was off, FleetBar quit for a
    /// while and half an hour no server answered (so This Mac's way out
    /// reads down then too). The GPU and the disks are read only while a
    /// window is open, so they have values for half an hour in every six.
    private static func longHistory(
        before first: Date,
        now: Date,
        seed: UInt64,
        cores: Int,
        memoryTotal: Double,
        local: Bool,
        linux: Bool,
        gpu: Bool
    ) -> [HistoryBucket] {
        var wobble = Wobble(state: seed ^ 0x9E37_79B9)
        var buckets: [HistoryBucket] = []
        for tier in HistoryTier.allCases {
            let end = tier.start(of: first)
            var start = tier.start(of: now.addingTimeInterval(-tier.retention))
            let rounds = Int(tier.duration / 10)
            while start < end {
                defer { start = start.addingTimeInterval(tier.duration) }
                let ago = now.timeIntervalSince(start)
                let night = ago.truncatingRemainder(dividingBy: 86_400)
                let away = (night > 13.5 * 3_600 && night < 20 * 3_600) || (ago > 4 * 86_400 && ago < 5 * 86_400) || (ago > 5.2 * 3_600 && ago < 6 * 3_600)
                if away {
                    // A server's recorder kept its ten minutes meanwhile.
                    if !local, tier == .tenMinutes {
                        buckets.append(recorded(start, cores: cores, memoryTotal: memoryTotal, linux: linux, wobble: &wobble))
                    }
                    continue
                }
                // Half an hour no server answered: This Mac had no way out.
                let offline = ago > 8.5 * 3_600 && ago < 9 * 3_600
                let unanswered = !local && offline
                let windowOpen = ago.truncatingRemainder(dividingBy: 6 * 3_600) < 1_800
                var bucket = HistoryBucket(start: start, tier: tier)
                for round in 0 ..< rounds {
                    guard !unanswered else {
                        bucket.add(answered: false, values: [])
                        continue
                    }
                    let t = start.timeIntervalSince1970 + Double(round) * 10
                    let phase = (86_400 - night) / 86_400 * 2 * Double.pi
                    let burst = Int(t / 600) % 23 == 0 ? 45.0 : 0
                    let cpu = min(100, max(1, 20 + 14 * sin(phase) + 6 * sin(t / 1_300) + wobble.next() * 14 + burst * wobble.next()))
                    var values: [(HistorySeries, Double)] = [
                        (.cpu, cpu), (.cpuUser, cpu * 0.64), (.cpuSystem, cpu * 0.27),
                        (.load1, cpu / 100 * Double(cores) * (0.8 + wobble.next() * 0.3)),
                        (.load5, cpu / 100 * Double(cores) * 0.8), (.load15, cpu / 100 * Double(cores) * 0.7),
                        (.memoryUsed, memoryTotal * (0.44 + 0.05 * sin(phase / 2)) + wobble.next() * 0.3e9),
                        (.memoryTotal, memoryTotal), (.swapUsed, 0.6 * 1_073_741_824),
                        (.receive, max(0, 2_400_000 + 1_700_000 * sin(phase * 3) + wobble.next() * 1_500_000 + burst * 120_000)),
                        (.transmit, max(0, 600_000 + 300_000 * sin(phase * 2) + wobble.next() * 300_000)),
                        (.roundTrip, (local ? 0.004 : 0.17) + wobble.next() * (local ? 0.004 : 0.09) + (round % 61 == 7 ? (local ? 0.01 : 0.6) : 0)),
                    ]
                    if linux {
                        values.append((.cpuIOWait, cpu * 0.09))
                    }
                    if local {
                        values.append((.link, offline ? 0 : 1))
                    }
                    if windowOpen {
                        values.append((.diskRead, max(0, 1_300_000 + 1_000_000 * sin(t / 700) + wobble.next() * 600_000 + burst * 300_000)))
                        values.append((.diskWrite, max(0, 650_000 + 400_000 * sin(t / 550) + wobble.next() * 300_000)))
                        if gpu {
                            values.append((.gpu, min(100, max(0, 14 + 10 * sin(t / 500) + wobble.next() * 8))))
                            values.append((.gpuMemory, 1.4e9 + wobble.next() * 0.2e9))
                        }
                    }
                    bucket.add(answered: true, values: values)
                }
                buckets.append(bucket)
            }
        }
        return buckets
    }

    /// A recorder's bucket: one reading, the interval's averages.
    private static func recorded(_ start: Date, cores: Int, memoryTotal: Double, linux: Bool, wobble: inout Wobble) -> HistoryBucket {
        var bucket = HistoryBucket(start: start, tier: .tenMinutes, source: .recorder)
        let cpu = 6 + wobble.next() * 6
        var values: [(HistorySeries, Double)] = [
            (.cpu, cpu), (.cpuUser, cpu * 0.6), (.cpuSystem, cpu * 0.3),
            (.load1, cpu / 100 * Double(cores)), (.load5, cpu / 100 * Double(cores) * 0.9), (.load15, cpu / 100 * Double(cores) * 0.8),
            (.memoryUsed, memoryTotal * 0.38), (.memoryTotal, memoryTotal), (.swapUsed, 0.6 * 1_073_741_824),
            (.receive, 300_000 + wobble.next() * 200_000), (.transmit, 80_000 + wobble.next() * 40_000),
            (.diskRead, 90_000 + wobble.next() * 60_000), (.diskWrite, 400_000 + wobble.next() * 200_000),
            (.roundSpacing, 600),
        ]
        if linux {
            values.append((.cpuIOWait, cpu * 0.1))
        }
        bucket.add(answered: true, values: values)
        return bucket
    }

    private static func commandLine(for name: String) -> String {
        switch name {
        case "node": "/usr/local/bin/node --enable-source-maps /srv/app/dist/server.js"
        case "postgres": "postgres: 16/main: checkpointer"
        case "python3": "/usr/bin/python3 -m worker --queue default"
        case "ffmpeg": "/opt/homebrew/bin/ffmpeg -i input.mov -c:v hevc_videotoolbox output.mp4"
        case "Xcode": "/Applications/Xcode.app/Contents/MacOS/Xcode"
        case "mds_stores": "/System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Support/mds_stores"
        case "Music": "/System/Applications/Music.app/Contents/MacOS/Music"
        case "Preview": "/System/Applications/Preview.app/Contents/MacOS/Preview"
        case "Safari": "/Applications/Safari.app/Contents/MacOS/Safari"
        case "swift-frontend": "/usr/bin/swift-frontend -frontend -c main.swift"
        case "WindowServer": "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer -daemon"
        default: name
        }
    }
}
