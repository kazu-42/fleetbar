#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// One round of one host as the agent reports it: rates and shares over the
/// time since its previous round, which it keeps in memory, and the values
/// that need no difference. Bytes are bytes and rates bytes per second;
/// percentages run 0-100 (a process's CPU is a share of one core). FleetBar
/// turns it into its own reading; the fields follow that reading's, so a
/// Mac's agent sends what This Mac shows.
public struct AgentRound: Codable, Sendable, Equatable {
    /// The first round of a session: nothing to take rates against yet.
    public var baseline: Bool
    public var hostname: String
    /// "Ubuntu 24.04.5 LTS", "macOS 26.6.1".
    public var release: String
    /// `uname -s`: "Linux" or "Darwin".
    public var kernel: String
    public var uptime: Double
    /// Busy share of all CPUs; nil in a baseline.
    public var cpu: Double?
    public var cpuParts: CPUParts?
    /// Logical CPUs.
    public var cores: Int?
    /// Busy share of each logical CPU.
    public var coreUse: [Double]
    /// The 1, 5 and 15 minute load averages.
    public var load: [Double]
    public var memory: Memory
    /// Every mounted filesystem with blocks; FleetBar picks the ones it
    /// shows.
    public var disks: [Disk]
    /// Every interface's traffic.
    public var interfaces: [Interface]
    public var diskIO: DiskRates?
    public var processes: Processes?
    public var gpus: [GPU]
    /// The CPU's performance levels (Apple silicon), fastest first.
    public var levels: [Level]
    public var primaryInterface: PrimaryInterface?
    public var sensors: [Sensor]
    /// The busiest of this user's own processes by disk reads and writes.
    public var processIO: [ProcessIO]
    public var battery: Battery?

    public init(
        baseline: Bool = false,
        hostname: String,
        release: String,
        kernel: String,
        uptime: Double,
        cpu: Double? = nil,
        cpuParts: CPUParts? = nil,
        cores: Int? = nil,
        coreUse: [Double] = [],
        load: [Double] = [],
        memory: Memory,
        disks: [Disk] = [],
        interfaces: [Interface] = [],
        diskIO: DiskRates? = nil,
        processes: Processes? = nil,
        gpus: [GPU] = [],
        levels: [Level] = [],
        primaryInterface: PrimaryInterface? = nil,
        sensors: [Sensor] = [],
        processIO: [ProcessIO] = [],
        battery: Battery? = nil
    ) {
        self.baseline = baseline
        self.hostname = hostname
        self.release = release
        self.kernel = kernel
        self.uptime = uptime
        self.cpu = cpu
        self.cpuParts = cpuParts
        self.cores = cores
        self.coreUse = coreUse
        self.load = load
        self.memory = memory
        self.disks = disks
        self.interfaces = interfaces
        self.diskIO = diskIO
        self.processes = processes
        self.gpus = gpus
        self.levels = levels
        self.primaryInterface = primaryInterface
        self.sensors = sensors
        self.processIO = processIO
        self.battery = battery
    }

    public struct CPUParts: Codable, Sendable, Equatable {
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

    public struct Memory: Codable, Sendable, Equatable {
        public var used: Double
        public var total: Double
        public var swapUsed: Double
        public var swapTotal: Double
        /// The parts a platform reports, by FleetBar's names: used, app,
        /// wired, compressed, tagStorage, cached, buffers, available, free.
        public var parts: [Part]
        /// macOS's pressure level: 1 normal, 2 warning, 4 critical.
        public var pressure: Int?

        public init(used: Double, total: Double, swapUsed: Double, swapTotal: Double, parts: [Part] = [], pressure: Int? = nil) {
            self.used = used
            self.total = total
            self.swapUsed = swapUsed
            self.swapTotal = swapTotal
            self.parts = parts
            self.pressure = pressure
        }

        public struct Part: Codable, Sendable, Equatable {
            public var kind: String
            public var bytes: Double

            public init(kind: String, bytes: Double) {
                self.kind = kind
                self.bytes = bytes
            }
        }
    }

    public struct Disk: Codable, Sendable, Equatable {
        public var mount: String
        public var size: Double
        public var used: Double
        /// Available without root, as df's Available column.
        public var free: Double

        public init(mount: String, size: Double, used: Double, free: Double) {
            self.mount = mount
            self.size = size
            self.used = used
            self.free = free
        }
    }

    public struct Interface: Codable, Sendable, Equatable {
        public var device: String
        public var receive: Int
        public var transmit: Int

        public init(device: String, receive: Int, transmit: Int) {
            self.device = device
            self.receive = receive
            self.transmit = transmit
        }
    }

    public struct DiskRates: Codable, Sendable, Equatable {
        public var read: Double
        public var write: Double
        public var totalRead: Double
        public var totalWritten: Double

        public init(read: Double, write: Double, totalRead: Double, totalWritten: Double) {
            self.read = read
            self.write = write
            self.totalRead = totalRead
            self.totalWritten = totalWritten
        }
    }

    public struct Processes: Codable, Sendable, Equatable {
        public var byCPU: [Process]
        public var byMemory: [Process]
        /// Every user's processes, or only this user's.
        public var allUsers: Bool

        public init(byCPU: [Process], byMemory: [Process], allUsers: Bool) {
            self.byCPU = byCPU
            self.byMemory = byMemory
            self.allUsers = allUsers
        }
    }

    public struct Process: Codable, Sendable, Equatable {
        public var pid: Int
        /// The kernel's short name (Linux `comm`); FleetBar names the
        /// process from `args` when it has them.
        public var name: String
        public var args: String?
        public var user: String
        public var cpu: Double
        public var resident: Double?
        public var memoryPercent: Double?
        public var elapsed: Double?

        public init(pid: Int, name: String, args: String? = nil, user: String, cpu: Double, resident: Double? = nil, memoryPercent: Double? = nil, elapsed: Double? = nil) {
            self.pid = pid
            self.name = name
            self.args = args
            self.user = user
            self.cpu = cpu
            self.resident = resident
            self.memoryPercent = memoryPercent
            self.elapsed = elapsed
        }
    }

    public struct GPU: Codable, Sendable, Equatable {
        public var name: String
        /// "apple" or "nvidia".
        public var vendor: String
        public var utilization: Double?
        public var renderer: Double?
        public var tiler: Double?
        public var memoryUsed: Double?
        public var memoryLimit: Double?
        public var cores: Int?

        public init(name: String, vendor: String, utilization: Double? = nil, renderer: Double? = nil, tiler: Double? = nil, memoryUsed: Double? = nil, memoryLimit: Double? = nil, cores: Int? = nil) {
            self.name = name
            self.vendor = vendor
            self.utilization = utilization
            self.renderer = renderer
            self.tiler = tiler
            self.memoryUsed = memoryUsed
            self.memoryLimit = memoryLimit
            self.cores = cores
        }
    }

    public struct Level: Codable, Sendable, Equatable {
        public var name: String
        /// "efficiency", "performance", "super" or "other".
        public var kind: String
        public var cores: Int

        public init(name: String, kind: String, cores: Int) {
            self.name = name
            self.kind = kind
            self.cores = cores
        }
    }

    public struct PrimaryInterface: Codable, Sendable, Equatable {
        public var name: String
        public var isUp: Bool
        public var address: String?

        public init(name: String, isUp: Bool, address: String?) {
            self.name = name
            self.isUp = isUp
            self.address = address
        }
    }

    /// A temperature, in degrees Celsius.
    public struct Sensor: Codable, Sendable, Equatable {
        /// The chip ("nvme", "coretemp", "k10temp").
        public var chip: String
        public var label: String
        public var celsius: Double

        public init(chip: String, label: String, celsius: Double) {
            self.chip = chip
            self.label = label
            self.celsius = celsius
        }
    }

    public struct ProcessIO: Codable, Sendable, Equatable {
        public var pid: Int
        public var name: String
        public var read: Double
        public var write: Double

        public init(pid: Int, name: String, read: Double, write: Double) {
            self.pid = pid
            self.name = name
            self.read = read
            self.write = write
        }
    }

    public struct Battery: Codable, Sendable, Equatable {
        public var level: Double
        public var onAC: Bool
        public var isCharging: Bool
        public var isCharged: Bool
        public var minutesRemaining: Int?
        public var health: Int?
        public var cycles: Int?

        public init(level: Double, onAC: Bool, isCharging: Bool, isCharged: Bool, minutesRemaining: Int? = nil, health: Int? = nil, cycles: Int? = nil) {
            self.level = level
            self.onAC = onAC
            self.isCharging = isCharging
            self.isCharged = isCharged
            self.minutesRemaining = minutesRemaining
            self.health = health
            self.cycles = cycles
        }
    }
}
