#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// FleetBar's version, as Support/Info.plist gives it (a test keeps the two
/// equal). The CLI's envelope and `--version` carry it.
public enum FleetBarVersion {
    public static let current = "0.1.0"
}

/// The `data` of `fleetbar status`: every host's latest reading as the
/// running app holds it (or as one sampling of its own read it; on a
/// server, as the owner's Mac last sent it, with the server's own reading
/// fresh), with how old it is and where it came from, for agents that
/// decide where to run work. Schema version 1, documented in docs/agents.md. Bytes are bytes,
/// shares are percent (0-100, a process's CPU a share of one core), times
/// are ISO 8601 in UTC, and no value is a localized string. A field a host
/// could not report is left out.
public struct FleetSnapshot: Codable, Sendable, Equatable {
    public static let schemaVersion = 1
    /// `--max-age` unless given: four rounds at the default closed interval
    /// of 30 s, twice that in Low Power Mode.
    public static let defaultMaxAge: Double = 120

    public var schemaVersion: Int
    public var generatedAt: Date
    /// False when the app was not running and the CLI sampled every host
    /// once itself; on a server, false when the owner's Mac is not
    /// connected.
    public var appRunning: Bool
    /// A host whose reading is older than this many seconds is `stale`.
    public var maxAgeSeconds: Double
    /// The running app's version; absent when the CLI sampled on its own.
    public var appVersion: String?
    public var hosts: [Host]

    public init(generatedAt: Date, appRunning: Bool, maxAgeSeconds: Double, appVersion: String? = nil, hosts: [Host]) {
        schemaVersion = Self.schemaVersion
        self.generatedAt = generatedAt
        self.appRunning = appRunning
        self.maxAgeSeconds = maxAgeSeconds
        self.appVersion = appVersion
        self.hosts = hosts
    }

    /// A server's agent as the app last saw it.
    public struct Agent: Codable, Sendable, Equatable {
        /// `checking`, `inUse`, `installing`, `failed`, `unsupported` or `off`.
        public var state: String
        /// The agent's version while it is in use.
        public var version: String?
        /// The version of `fleetbar` on the server (`~/.local/bin/fleetbar`,
        /// the agent answering as the CLI), once FleetBar has checked it;
        /// absent while it shares nothing with the server's agents.
        public var cli: String?
        /// The version of the fleetbar skill FleetBar keeps in the server's
        /// skill folders, when every copy is this build's.
        public var skill: String?
        /// Why the CLI or the skill could not be installed there.
        public var problem: String?
        /// The recorder FleetBar runs there while the Mac is away; absent
        /// until FleetBar has checked it.
        public var recorder: Recorder?

        public init(state: String, version: String? = nil, cli: String? = nil, skill: String? = nil, problem: String? = nil, recorder: Recorder? = nil) {
            self.state = state
            self.version = version
            self.cli = cli
            self.skill = skill
            self.problem = problem
            self.recorder = recorder
        }

        /// A server's recorder (`fleetbar-agent record`).
        public struct Recorder: Codable, Sendable, Equatable {
            /// `running`, `stopped`, `off`, `unsupported` or `failed`.
            public var state: String
            /// The agent version it runs.
            public var version: String?
            /// Seconds from its newest ten-minute bucket's end to now; absent
            /// before the first. It grows between FleetBar's checks (on
            /// connect, once the ten minutes after are over, then hourly),
            /// so read it with `checkedAgeSeconds`.
            public var newestAgeSeconds: Double?
            /// Seconds since FleetBar last heard from the recorder.
            public var checkedAgeSeconds: Double?
            /// Why it could not be installed or started.
            public var problem: String?

            public init(state: String, version: String? = nil, newestAgeSeconds: Double? = nil, checkedAgeSeconds: Double? = nil, problem: String? = nil) {
                self.state = state
                self.version = version
                self.newestAgeSeconds = newestAgeSeconds
                self.checkedAgeSeconds = checkedAgeSeconds
                self.problem = problem
            }

            /// From what the recorder said about itself at `checked`.
            public init(running status: RecorderStatus, checked: Date, now: Date) {
                self.init(
                    state: "running",
                    version: status.version,
                    newestAgeSeconds: status.newest.map { max(0, now.timeIntervalSince1970 - Double($0) - 600).rounded() },
                    checkedAgeSeconds: max(0, now.timeIntervalSince(checked)).rounded()
                )
            }
        }
    }

    /// This Mac's connection. FleetBar reads This Mac in its own process,
    /// so its rounds never fail; this says whether the Mac itself got out:
    /// the network path macOS reports (NWPathMonitor) and whether a server
    /// answered FleetBar's rounds. No network name or address.
    public struct Connectivity: Codable, Sendable, Equatable {
        /// `satisfied`, `unsatisfied` or `requiresConnection`; absent before
        /// macOS reported a path.
        public var path: String?
        /// The kind of interface the path goes through: `wifi`,
        /// `wiredEthernet`, `cellular` or `other`; absent without one.
        public var interface: String?
        /// When the path last changed, or FleetBar first learned it.
        public var changedAt: Date?
        /// This Mac's latest round: `up` (the path was there and a server
        /// answered, or there is no server to ask), `down` (no path, or no
        /// server answered: also when every server is down at once) or
        /// `unknown` (no path reported yet, or no server round since a
        /// resume or a path change).
        public var lastRound: String

        public init(path: String?, interface: String?, changedAt: Date?, lastRound: String) {
            self.path = path
            self.interface = interface
            self.changedAt = changedAt
            self.lastRound = lastRound
        }
    }

    public enum Kind: String, Codable, Sendable {
        /// The Mac FleetBar runs on, where the CLI asks it.
        case local
        case linux
        case macos
    }

    /// How the reading was taken.
    public enum Source: String, Codable, Sendable {
        /// This Mac, from its kernel.
        case native
        /// A server, by FleetBar's agent on it.
        case agent
        /// A server, by MachineStatus's commands over ssh.
        case machinestatus
        /// Sampled once by the CLI itself; the app was not running.
        case oneshot
        /// On a server: this host, read by fleetbar there a moment ago.
        case here = "self"
        /// On a server: another host, as the owner's Mac last read it and
        /// sent it down its connection.
        case fleet
    }

    public struct Host: Codable, Sendable, Equatable {
        /// The name in hosts.json.
        public var name: String
        /// The ssh destination to run work there; nil for this Mac.
        public var ssh: String?
        /// nil until the host has answered once.
        public var kind: Kind?
        /// "Ubuntu 24.04 LTS", "macOS 26.1".
        public var release: String?
        /// It answered its latest round.
        public var reachable: Bool
        public var consecutiveFailures: Int
        public var source: Source
        /// When the reading below was taken; nil before the first.
        public var sampledAt: Date?
        public var ageSeconds: Double?
        /// No reading, or one older than `maxAgeSeconds`.
        public var stale: Bool
        public var cpu: CPU?
        public var cores: Cores?
        public var load: Load?
        public var memory: Memory?
        /// Main disk first, then the largest.
        public var disks: [Disk]?
        public var network: Network?
        public var gpu: GPU?
        /// Only when asked for (`--procs`), busiest first.
        public var processes: [Process]?
        /// Whether `processes` are every user's or only this user's (a Mac
        /// lists only the user's own without root).
        public var processScope: ProcessScope?
        public var headroom: Headroom?
        /// A server's agent; absent for this Mac and in a one-off sampling.
        public var agent: Agent?
        /// This Mac's own connection (the local host, from the running app
        /// only): the network path macOS reports and whether its latest
        /// round got out.
        public var connectivity: Connectivity?
    }

    public struct CPU: Codable, Sendable, Equatable {
        public init(percent: Double, user: Double? = nil, system: Double? = nil, idle: Double, iowait: Double? = nil) {
            self.percent = percent
            self.user = user
            self.system = system
            self.idle = idle
            self.iowait = iowait
        }

        /// Busy share of all CPUs: user, system and nice time, and on Linux
        /// I/O wait.
        public var percent: Double
        public var user: Double?
        public var system: Double?
        public var idle: Double
        /// Linux only.
        public var iowait: Double?
    }

    public struct Cores: Codable, Sendable, Equatable {
        public init(logical: Int, kinds: [CoreKindCount]? = nil) {
            self.logical = logical
            self.kinds = kinds
        }

        /// Logical CPUs.
        public var logical: Int
        /// Apple silicon's kinds of cores, fastest first.
        public var kinds: [CoreKindCount]?
    }

    public struct CoreKindCount: Codable, Sendable, Equatable {
        public init(kind: String, count: Int) {
            self.kind = kind
            self.count = count
        }

        /// "super", "performance", "efficiency" or "other".
        public var kind: String
        public var count: Int
    }

    public struct Load: Codable, Sendable, Equatable {
        public init(one: Double, five: Double, fifteen: Double, perCore: Double? = nil) {
            self.one = one
            self.five = five
            self.fifteen = fifteen
            self.perCore = perCore
        }

        public var one: Double
        public var five: Double
        public var fifteen: Double
        /// `one` over logical CPUs: above 1 means work is waiting.
        public var perCore: Double?
    }

    public struct Memory: Codable, Sendable, Equatable {
        public init(totalBytes: Int64, usedBytes: Int64? = nil, availableBytes: Int64, swapUsedBytes: Int64, swapTotalBytes: Int64, pressure: String? = nil) {
            self.totalBytes = totalBytes
            self.usedBytes = usedBytes
            self.availableBytes = availableBytes
            self.swapUsedBytes = swapUsedBytes
            self.swapTotalBytes = swapTotalBytes
            self.pressure = pressure
        }

        public var totalBytes: Int64
        /// What the host counts as used; absent where the reading came from
        /// the owner's Mac to a server (only what placement needs travels).
        public var usedBytes: Int64?
        /// What a new process can have without swapping: Linux's
        /// MemAvailable, on a Mac total less used (cached files are given
        /// back on demand).
        public var availableBytes: Int64
        public var swapUsedBytes: Int64
        public var swapTotalBytes: Int64
        /// macOS only: "normal", "warning" or "critical".
        public var pressure: String?
    }

    public struct Disk: Codable, Sendable, Equatable {
        public init(mount: String, totalBytes: Int64, freeBytes: Int64) {
            self.mount = mount
            self.totalBytes = totalBytes
            self.freeBytes = freeBytes
        }

        public var mount: String
        public var totalBytes: Int64
        /// Available to a user without root, as df's Available column.
        public var freeBytes: Int64
    }

    public struct Network: Codable, Sendable, Equatable {
        public init(rxBytesPerSecond: Int, txBytesPerSecond: Int) {
            self.rxBytesPerSecond = rxBytesPerSecond
            self.txBytesPerSecond = txBytesPerSecond
        }

        /// Summed over physical interfaces.
        public var rxBytesPerSecond: Int
        public var txBytesPerSecond: Int
    }

    public struct GPU: Codable, Sendable, Equatable {
        public init(percent: Double) {
            self.percent = percent
        }

        /// The busiest GPU's utilisation.
        public var percent: Double
    }

    public struct Process: Codable, Sendable, Equatable {
        public init(pid: Int, name: String, user: String, cpuPercent: Double, rssBytes: Int64? = nil) {
            self.pid = pid
            self.name = name
            self.user = user
            self.cpuPercent = cpuPercent
            self.rssBytes = rssBytes
        }

        public var pid: Int
        public var name: String
        public var user: String
        /// Share of one core.
        public var cpuPercent: Double
        public var rssBytes: Int64?
    }

    public enum ProcessScope: String, Codable, Sendable {
        case all
        case user
    }

    public struct Headroom: Codable, Sendable, Equatable {
        public init(freeCores: Double?, availableMemoryBytes: Int64, busy: Bool) {
            self.freeCores = freeCores
            self.availableMemoryBytes = availableMemoryBytes
            self.busy = busy
        }

        /// Logical CPUs less the 1-minute load, at least 0; nil when the
        /// count is not known.
        public var freeCores: Double?
        public var availableMemoryBytes: Int64
        /// See `Headroom.isBusy`.
        public var busy: Bool

        /// The host has no room to spare: its load reaches 0.9 per core,
        /// less than a tenth of its memory is available, or macOS reports
        /// memory pressure.
        public static func isBusy(loadPerCore: Double?, availableBytes: Double, totalBytes: Double, pressure: String?) -> Bool {
            if let loadPerCore, loadPerCore >= 0.9 { return true }
            if totalBytes > 0, availableBytes < totalBytes * 0.1 { return true }
            if let pressure, pressure != "normal" { return true }
            return false
        }
    }

    /// The encoder for the snapshot and `pick`: sorted keys, dates in ISO
    /// 8601. `pretty` for a person, one line for the socket.
    public static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// The figures of one reading that a snapshot's entry is made from,
/// whichever sampler took them: FleetBar's reading of a host on the Mac,
/// or fleetbar's own reading of its host on a server.
public struct FleetReading: Sendable, Equatable {
    /// `uname -s`: "Linux" or "Darwin"; nil when not known.
    public var kernel: String?
    public var release: String
    public var date: Date
    public var cpuPercent: Double
    public var cpuUser: Double?
    public var cpuSystem: Double?
    public var cpuIOWait: Double?
    public var logicalCores: Int?
    public var coreKinds: [FleetSnapshot.CoreKindCount]
    public var load1: Double
    public var load5: Double
    public var load15: Double
    public var memoryTotalBytes: Double
    public var memoryUsedBytes: Double
    /// Linux's MemAvailable, or total less used.
    public var memoryAvailableBytes: Double
    public var swapUsedBytes: Double
    public var swapTotalBytes: Double
    /// "normal", "warning" or "critical" (macOS).
    public var pressure: String?
    /// Main disk first.
    public var disks: [FleetSnapshot.Disk]
    public var receiveBytesPerSecond: Int?
    public var transmitBytesPerSecond: Int?
    public var gpuPercent: Double?
    /// The busiest by CPU, first to last; nil when the round listed none.
    public var processes: [FleetSnapshot.Process]?
    public var processScope: FleetSnapshot.ProcessScope?

    public init(
        kernel: String?, release: String, date: Date, cpuPercent: Double, cpuUser: Double? = nil, cpuSystem: Double? = nil, cpuIOWait: Double? = nil,
        logicalCores: Int?, coreKinds: [FleetSnapshot.CoreKindCount] = [], load1: Double, load5: Double, load15: Double,
        memoryTotalBytes: Double, memoryUsedBytes: Double, memoryAvailableBytes: Double, swapUsedBytes: Double, swapTotalBytes: Double, pressure: String? = nil,
        disks: [FleetSnapshot.Disk], receiveBytesPerSecond: Int? = nil, transmitBytesPerSecond: Int? = nil, gpuPercent: Double? = nil,
        processes: [FleetSnapshot.Process]? = nil, processScope: FleetSnapshot.ProcessScope? = nil
    ) {
        self.kernel = kernel
        self.release = release
        self.date = date
        self.cpuPercent = cpuPercent
        self.cpuUser = cpuUser
        self.cpuSystem = cpuSystem
        self.cpuIOWait = cpuIOWait
        self.logicalCores = logicalCores
        self.coreKinds = coreKinds
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryAvailableBytes = memoryAvailableBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.pressure = pressure
        self.disks = disks
        self.receiveBytesPerSecond = receiveBytesPerSecond
        self.transmitBytesPerSecond = transmitBytesPerSecond
        self.gpuPercent = gpuPercent
        self.processes = processes
        self.processScope = processScope
    }

    /// `load1` over the logical CPUs; nil when their count is not known.
    public var loadPerCore: Double? {
        guard let logicalCores, logicalCores > 0 else { return nil }
        return load1 / Double(logicalCores)
    }
}

extension FleetSnapshot.Host {
    /// One host's entry from its latest reading (nil before the first),
    /// how many rounds in a row failed since, and how it was read. Process
    /// lists only with `processes`.
    public init(
        name: String,
        ssh: String?,
        isLocal: Bool,
        reading: FleetReading?,
        consecutiveFailures: Int,
        source: FleetSnapshot.Source,
        now: Date,
        maxAge: Double,
        processes includeProcesses: Bool
    ) {
        self.name = name
        self.ssh = ssh
        self.consecutiveFailures = consecutiveFailures
        self.source = source
        reachable = reading != nil && consecutiveFailures == 0
        guard let reading else {
            kind = isLocal ? .local : nil
            stale = true
            return
        }
        kind = isLocal ? .local : (reading.kernel == "Linux" ? .linux : (reading.kernel == "Darwin" ? .macos : nil))
        release = reading.release.isEmpty ? nil : reading.release
        sampledAt = reading.date
        let age = max(0, now.timeIntervalSince(reading.date))
        ageSeconds = Snap.round(age, 1)
        stale = age > maxAge

        cpu = FleetSnapshot.CPU(
            percent: Snap.round(reading.cpuPercent, 1),
            user: reading.cpuUser.map { Snap.round($0, 1) },
            system: reading.cpuSystem.map { Snap.round($0, 1) },
            idle: Snap.round(max(0, 100 - reading.cpuPercent), 1),
            iowait: reading.cpuIOWait.map { Snap.round($0, 1) }
        )
        if let logical = reading.logicalCores, logical > 0 {
            cores = FleetSnapshot.Cores(logical: logical, kinds: reading.coreKinds.isEmpty ? nil : reading.coreKinds)
        }
        let perCore = reading.loadPerCore
        load = FleetSnapshot.Load(
            one: Snap.round(reading.load1, 2),
            five: Snap.round(reading.load5, 2),
            fifteen: Snap.round(reading.load15, 2),
            perCore: perCore.map { Snap.round($0, 3) }
        )
        let available = min(max(0, reading.memoryAvailableBytes), max(0, reading.memoryTotalBytes))
        memory = FleetSnapshot.Memory(
            totalBytes: Snap.bytes(reading.memoryTotalBytes),
            usedBytes: Snap.bytes(reading.memoryUsedBytes),
            availableBytes: Snap.bytes(available),
            swapUsedBytes: Snap.bytes(reading.swapUsedBytes),
            swapTotalBytes: Snap.bytes(reading.swapTotalBytes),
            pressure: reading.pressure
        )
        disks = reading.disks
        if let receive = reading.receiveBytesPerSecond, let transmit = reading.transmitBytesPerSecond {
            network = FleetSnapshot.Network(rxBytesPerSecond: receive, txBytesPerSecond: transmit)
        }
        if let busiest = reading.gpuPercent {
            gpu = FleetSnapshot.GPU(percent: Snap.round(busiest, 1))
        }
        // Left out where the round read none (a closed popover's), so an
        // empty list means no process to list.
        if includeProcesses, let rows = reading.processes {
            processes = rows.map {
                FleetSnapshot.Process(pid: $0.pid, name: $0.name, user: $0.user, cpuPercent: Snap.round($0.cpuPercent, 1), rssBytes: $0.rssBytes)
            }
            processScope = reading.processScope
        }
        headroom = FleetSnapshot.Headroom(
            freeCores: reading.logicalCores.flatMap { $0 > 0 ? Snap.round(max(0, Double($0) - reading.load1), 2) : nil },
            availableMemoryBytes: Snap.bytes(available),
            busy: FleetSnapshot.Headroom.isBusy(loadPerCore: perCore, availableBytes: available, totalBytes: reading.memoryTotalBytes, pressure: reading.pressure)
        )
    }
}

/// The snapshot's arithmetic.
public enum Snap {
    private static let scales: [Double] = [1, 10, 100, 1000, 10000]

    public static func round(_ value: Double, _ places: Int) -> Double {
        guard value.isFinite else { return 0 }
        let scale = scales[min(max(places, 0), scales.count - 1)]
        return (value * scale).rounded() / scale
    }

    public static func bytes(_ value: Double) -> Int64 {
        value.isFinite && value > 0 ? Int64(min(value, Double(Int64.max)).rounded()) : 0
    }
}

/// What a `refresh` request does for one host.
public enum RefreshPlan {
    /// A refresh starts at most one round per host this often; a reading
    /// that recent is fresh whatever the request's age.
    public static let minimumInterval: Double = 5

    public enum Decision: Sendable, Equatable {
        /// Its reading is recent enough (and has processes, if asked).
        case fresh
        /// A round is running; its result is the fresh reading.
        case wait
        /// Run a round now.
        case start
        /// A refresh started one less than `minimumInterval` ago.
        case tooSoon
    }

    /// `age` of the latest reading (nil before the first), whether it has
    /// a process list, and seconds since a refresh last started a round
    /// for the host that would do for this request (one that listed
    /// processes, when they are wanted; nil if none did).
    public static func decide(age: Double?, hasProcesses: Bool, wantsProcesses: Bool, maxAge: Double, inFlight: Bool, sinceRefresh: Double?) -> Decision {
        if inFlight { return .wait }
        let recent = age.map { $0 <= max(maxAge, 0) || $0 < minimumInterval } ?? false
        if recent, !wantsProcesses || hasProcesses { return .fresh }
        if let sinceRefresh, sinceRefresh < minimumInterval { return .tooSoon }
        return .start
    }
}
