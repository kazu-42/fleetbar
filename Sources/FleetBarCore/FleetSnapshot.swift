import Foundation

/// FleetBar's version, as Support/Info.plist gives it (a test keeps the two
/// equal). The CLI's envelope and `--version` carry it.
public enum FleetBarVersion {
    public static let current = "0.1.0"
}

/// The `data` of `fleetbar status`: every host's latest reading as the
/// running app holds it (or as one sampling of its own read it), with how
/// old it is and where it came from, for agents that decide where to run
/// work. Schema version 1, documented in docs/agents.md. Bytes are bytes,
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
    /// once itself.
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

        public init(state: String, version: String? = nil) {
            self.state = state
            self.version = version
        }
    }

    public enum Kind: String, Codable, Sendable {
        /// The Mac FleetBar runs on.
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
    }

    public struct CPU: Codable, Sendable, Equatable {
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
        /// Logical CPUs.
        public var logical: Int
        /// Apple silicon's kinds of cores, fastest first.
        public var kinds: [CoreKindCount]?
    }

    public struct CoreKindCount: Codable, Sendable, Equatable {
        /// "super", "performance", "efficiency" or "other".
        public var kind: String
        public var count: Int
    }

    public struct Load: Codable, Sendable, Equatable {
        public var one: Double
        public var five: Double
        public var fifteen: Double
        /// `one` over logical CPUs: above 1 means work is waiting.
        public var perCore: Double?
    }

    public struct Memory: Codable, Sendable, Equatable {
        public var totalBytes: Int64
        public var usedBytes: Int64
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
        public var mount: String
        public var totalBytes: Int64
        /// Available to a user without root, as df's Available column.
        public var freeBytes: Int64
    }

    public struct Network: Codable, Sendable, Equatable {
        /// Summed over physical interfaces.
        public var rxBytesPerSecond: Int
        public var txBytesPerSecond: Int
    }

    public struct GPU: Codable, Sendable, Equatable {
        /// The busiest GPU's utilisation.
        public var percent: Double
    }

    public struct Process: Codable, Sendable, Equatable {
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
        /// Logical CPUs less the 1-minute load, at least 0; nil when the
        /// count is not known.
        public var freeCores: Double?
        public var availableMemoryBytes: Int64
        /// See `Headroom.isBusy`.
        public var busy: Bool

        /// The host has no room to spare: its load reaches 0.9 per core,
        /// less than a tenth of its memory is available, or macOS reports
        /// memory pressure.
        public static func isBusy(loadPerCore: Double?, availableBytes: Double, totalBytes: Double, pressure: MemoryPressure?) -> Bool {
            if let loadPerCore, loadPerCore >= 0.9 { return true }
            if totalBytes > 0, availableBytes < totalBytes * 0.1 { return true }
            if let pressure, pressure != .normal { return true }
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

extension FleetSnapshot.Host {
    /// One host's entry from its latest reading (nil before the first),
    /// how many rounds in a row failed since, and how it was read. Process
    /// lists only with `processes`.
    public init(
        entry: HostEntry,
        reading: HostReading?,
        consecutiveFailures: Int,
        source: FleetSnapshot.Source,
        now: Date,
        maxAge: Double,
        processes includeProcesses: Bool
    ) {
        name = entry.name
        ssh = entry.ssh
        self.consecutiveFailures = consecutiveFailures
        self.source = source
        reachable = reading != nil && consecutiveFailures == 0
        guard let reading else {
            kind = entry.isLocal ? .local : nil
            stale = true
            return
        }
        kind = entry.isLocal ? .local : (reading.kernel == "Linux" ? .linux : (reading.kernel == "Darwin" ? .macos : nil))
        release = reading.release.isEmpty ? nil : reading.release
        sampledAt = reading.date
        let age = max(0, now.timeIntervalSince(reading.date))
        ageSeconds = Snap.round(age, 1)
        stale = age > maxAge

        cpu = FleetSnapshot.CPU(
            percent: Snap.round(reading.cpuPercent, 1),
            user: reading.cpuBreakdown.map { Snap.round($0.user, 1) },
            system: reading.cpuBreakdown.map { Snap.round($0.system, 1) },
            idle: Snap.round(max(0, 100 - reading.cpuPercent), 1),
            iowait: reading.cpuBreakdown?.ioWait.map { Snap.round($0, 1) }
        )
        if let logical = reading.cores, logical > 0 {
            let kinds = reading.coreLevels.map { FleetSnapshot.CoreKindCount(kind: $0.kind.rawValue, count: $0.logicalCores) }
            cores = FleetSnapshot.Cores(logical: logical, kinds: kinds.isEmpty ? nil : kinds)
        }
        let perCore = reading.loadPerCore
        load = FleetSnapshot.Load(
            one: Snap.round(reading.load1, 2),
            five: Snap.round(reading.load5, 2),
            fifteen: Snap.round(reading.load15, 2),
            perCore: perCore.map { Snap.round($0, 3) }
        )
        let available = Snap.availableMemory(reading)
        let pressure = reading.memoryBreakdown?.pressure
        memory = FleetSnapshot.Memory(
            totalBytes: Snap.bytes(reading.memoryTotalBytes),
            usedBytes: Snap.bytes(reading.memoryUsedBytes),
            availableBytes: Snap.bytes(available),
            swapUsedBytes: Snap.bytes(reading.swapUsedBytes),
            swapTotalBytes: Snap.bytes(reading.swapTotalBytes),
            pressure: pressure.map(Snap.name)
        )
        disks = reading.disks.map { FleetSnapshot.Disk(mount: $0.mountPoint, totalBytes: Snap.bytes($0.sizeBytes), freeBytes: Snap.bytes($0.freeBytes)) }
        if let receive = reading.receiveBytesPerSecond, let transmit = reading.transmitBytesPerSecond {
            network = FleetSnapshot.Network(rxBytesPerSecond: receive, txBytesPerSecond: transmit)
        }
        if let busiest = reading.gpus.compactMap(\.deviceUtilization).max() {
            gpu = FleetSnapshot.GPU(percent: Snap.round(busiest, 1))
        }
        // Left out where the round read none (a closed popover's), so an
        // empty list means no process to list.
        if includeProcesses, reading.processTable != nil || !reading.topProcesses.isEmpty {
            let table = reading.processTable
            let rows = table?.byCPU ?? reading.topProcesses
            processes = rows.map {
                FleetSnapshot.Process(
                    pid: $0.pid,
                    name: $0.command,
                    user: $0.user,
                    cpuPercent: Snap.round($0.cpuPercent, 1),
                    rssBytes: $0.residentBytes.map(Snap.bytes)
                )
            }
            if let table {
                processScope = table.allUsers ? .all : .user
            } else if !rows.isEmpty {
                processScope = entry.isLocal ? .user : .all
            }
        }
        headroom = FleetSnapshot.Headroom(
            freeCores: reading.cores.flatMap { $0 > 0 ? Snap.round(max(0, Double($0) - reading.load1), 2) : nil },
            availableMemoryBytes: Snap.bytes(available),
            busy: FleetSnapshot.Headroom.isBusy(loadPerCore: perCore, availableBytes: available, totalBytes: reading.memoryTotalBytes, pressure: pressure)
        )
    }
}

/// The snapshot's arithmetic.
enum Snap {
    static func round(_ value: Double, _ places: Int) -> Double {
        guard value.isFinite else { return 0 }
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }

    static func bytes(_ value: Double) -> Int64 {
        value.isFinite && value > 0 ? Int64(min(value, Double(Int64.max)).rounded()) : 0
    }

    /// Linux's MemAvailable when the reading has it, otherwise total less
    /// used: what macOS and MachineStatus count as used leaves out memory
    /// the system gives back on demand.
    static func availableMemory(_ reading: HostReading) -> Double {
        if let available = reading.memoryBreakdown?.bytes(.available), available >= 0 {
            return min(available, reading.memoryTotalBytes)
        }
        return max(0, reading.memoryTotalBytes - reading.memoryUsedBytes)
    }

    static func name(_ pressure: MemoryPressure) -> String {
        switch pressure {
        case .normal: "normal"
        case .warning: "warning"
        case .critical: "critical"
        }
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
