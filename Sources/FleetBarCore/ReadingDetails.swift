import Foundation

// The parts of a reading only the detail window shows. Each platform fills
// what it reports and leaves the rest empty or nil.

/// How the busy share of all CPUs splits, in percent of all CPUs. macOS
/// has no iowait; MachineStatus reads no nice time on a Mac either.
public struct CPUBreakdown: Sendable, Equatable {
    public var user: Double
    public var system: Double
    public var ioWait: Double?
    public var nice: Double?

    public init(user: Double, system: Double, ioWait: Double? = nil, nice: Double? = nil) {
        self.user = user
        self.system = system
        self.ioWait = ioWait
        self.nice = nice
    }
}

/// macOS's memory pressure (`kern.memorystatus_vm_pressure_level`).
public enum MemoryPressure: Int, Sendable, Equatable {
    case normal = 1
    case warning = 2
    case critical = 4
}

/// The parts of physical memory a platform reports, in bytes.
public struct MemoryBreakdown: Sendable, Equatable {
    public enum Kind: Sendable, Equatable, Hashable {
        /// Linux: total less available. A Mac over SSH: MachineStatus's used.
        case used
        /// This Mac: anonymous pages less purgeable ones (App Memory).
        case app
        case wired
        case compressed
        /// This Mac with memory tagging: the tag storage macOS reserves.
        case tagStorage
        /// File-backed (and on a Mac purgeable) pages macOS or Linux can drop.
        case cached
        case buffers
        /// Linux's MemAvailable.
        case available
        case free
    }

    public struct Part: Sendable, Equatable, Identifiable {
        public var kind: Kind
        public var bytes: Double
        public var id: Kind { kind }

        public init(kind: Kind, bytes: Double) {
            self.kind = kind
            self.bytes = bytes
        }
    }

    public var parts: [Part]
    public var pressure: MemoryPressure?

    public init(parts: [Part], pressure: MemoryPressure? = nil) {
        self.parts = parts
        self.pressure = pressure
    }

    public func bytes(_ kind: Kind) -> Double? {
        parts.first { $0.kind == kind }?.bytes
    }
}

/// One network interface's traffic over a round.
public struct InterfaceTraffic: Sendable, Equatable, Identifiable {
    public var device: String
    /// Bytes per second.
    public var receive: Int
    public var transmit: Int
    /// Counted in the host's totals (`NetworkFilter.isPhysical`).
    public var isPhysical: Bool

    public var id: String { device }

    public init(device: String, receive: Int, transmit: Int, isPhysical: Bool) {
        self.device = device
        self.receive = receive
        self.transmit = transmit
        self.isPhysical = isPhysical
    }
}

/// One GPU. Apple silicon reports utilisation shares and the system memory
/// the GPU has in use and allocated; NVIDIA its own memory.
public struct GPUReading: Sendable, Equatable, Identifiable {
    public enum Vendor: Sendable, Equatable {
        case apple
        case nvidia
    }

    public var name: String
    public var vendor: Vendor
    /// Percent, 0-100.
    public var deviceUtilization: Double?
    public var rendererUtilization: Double?
    public var tilerUtilization: Double?
    public var memoryUsedBytes: Double?
    /// NVIDIA: the card's memory. Apple: system memory allocated to the GPU.
    public var memoryLimitBytes: Double?
    public var coreCount: Int?

    public var id: String { name }

    public init(
        name: String,
        vendor: Vendor,
        deviceUtilization: Double? = nil,
        rendererUtilization: Double? = nil,
        tilerUtilization: Double? = nil,
        memoryUsedBytes: Double? = nil,
        memoryLimitBytes: Double? = nil,
        coreCount: Int? = nil
    ) {
        self.name = name
        self.vendor = vendor
        self.deviceUtilization = deviceUtilization
        self.rendererUtilization = rendererUtilization
        self.tilerUtilization = tilerUtilization
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.coreCount = coreCount
    }
}

/// The processes the detail window lists, busiest first.
public struct ProcessTable: Sendable, Equatable {
    public var byCPU: [ProcessUsage]
    public var byMemory: [ProcessUsage]
    /// When the list was read. This Mac's list of every user's processes
    /// is read at most every five seconds, so it can be older than the
    /// round.
    public var date: Date
    /// Every user's processes (ps), or only this user's (This Mac's native
    /// list, which cannot see other users' processes).
    public var allUsers: Bool

    public init(byCPU: [ProcessUsage], byMemory: [ProcessUsage], date: Date, allUsers: Bool) {
        self.byCPU = byCPU
        self.byMemory = byMemory
        self.date = date
        self.allUsers = allUsers
    }

    /// The table's rows: up to `limit` busiest by CPU and by memory.
    public static let limit = 15

    /// Both orders of `processes`, `limit` rows each.
    public init(processes: [ProcessUsage], date: Date, allUsers: Bool) {
        self.init(
            byCPU: Array(processes.sorted { ($0.cpuPercent, -$0.pid) > ($1.cpuPercent, -$1.pid) }.prefix(Self.limit)),
            byMemory: Array(processes.sorted { ($0.residentBytes ?? 0, -$0.pid) > ($1.residentBytes ?? 0, -$1.pid) }.prefix(Self.limit)),
            date: date,
            allUsers: allUsers
        )
    }
}

/// A temperature sensor that reads without root (a Linux server's hwmon).
public struct TemperatureReading: Sendable, Equatable {
    /// The chip ("nvme", "k10temp", "coretemp").
    public var chip: String
    public var label: String
    public var celsius: Double

    public init(chip: String, label: String, celsius: Double) {
        self.chip = chip
        self.label = label
        self.celsius = celsius
    }
}

/// One of this user's processes and the disk traffic it caused over a
/// round. Only a process's own user can read its counters without root.
public struct ProcessIOUsage: Sendable, Equatable, Identifiable {
    public var pid: Int
    public var command: String
    public var readBytesPerSecond: Double
    public var writeBytesPerSecond: Double

    public var id: Int { pid }

    public init(pid: Int, command: String, readBytesPerSecond: Double, writeBytesPerSecond: Double) {
        self.pid = pid
        self.command = command
        self.readBytesPerSecond = readBytesPerSecond
        self.writeBytesPerSecond = writeBytesPerSecond
    }
}
