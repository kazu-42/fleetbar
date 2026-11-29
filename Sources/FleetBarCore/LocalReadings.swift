import Foundation

// The values LocalHostSampler reads from this Mac's kernel, and the
// arithmetic on them. No system calls here; LiveLocalSource makes those.

/// The kernel's CPU tick counters summed over every CPU
/// (`HOST_CPU_LOAD_INFO`). Each is 32 bits wide and wraps: at 100 ticks a
/// second on 18 CPUs the idle counter does so after about 27 days.
public struct CPUTicks: Sendable, Equatable {
    public var user: UInt32
    public var system: UInt32
    public var idle: UInt32
    public var nice: UInt32

    public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }

    /// The share of all CPUs that was busy (user, system or nice time)
    /// since `earlier`, 0-100; nil when no tick passed. Differences are
    /// taken modulo 2^32, so a counter that wrapped once in between is
    /// still counted right.
    public func busyPercent(since earlier: CPUTicks) -> Double? {
        let busy = Double(user &- earlier.user) + Double(system &- earlier.system) + Double(nice &- earlier.nice)
        let total = busy + Double(idle &- earlier.idle)
        guard total > 0 else { return nil }
        return min(100, busy / total * 100)
    }

    /// User, system and nice time since `earlier`, each in percent of all
    /// ticks; nil when no tick passed.
    public func breakdown(since earlier: CPUTicks) -> CPUBreakdown? {
        let user = Double(user &- earlier.user)
        let system = Double(system &- earlier.system)
        let nice = Double(nice &- earlier.nice)
        let total = user + system + nice + Double(idle &- earlier.idle)
        guard total > 0 else { return nil }
        return CPUBreakdown(user: user / total * 100, system: system / total * 100, nice: nice / total * 100)
    }
}

/// Physical memory and swap, in bytes.
public struct MemoryReading: Sendable, Equatable {
    /// `hw.memsize`.
    public var totalBytes: UInt64
    /// Activity Monitor's "Memory Used"; see `usedBytes(pageSize:…)`.
    public var usedBytes: UInt64
    /// `vm.swapusage`.
    public var swapTotalBytes: UInt64
    public var swapUsedBytes: UInt64
    /// App, wired, compressed, tag storage, cached and free memory, and the
    /// pressure, for the detail window.
    public var breakdown: MemoryBreakdown?

    public init(totalBytes: UInt64, usedBytes: UInt64, swapTotalBytes: UInt64, swapUsedBytes: UInt64, breakdown: MemoryBreakdown? = nil) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.swapTotalBytes = swapTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.breakdown = breakdown
    }

    /// Activity Monitor's "Memory Used" from `HOST_VM_INFO64` page counts:
    ///
    ///     used = (internal - purgeable + wired + compressor + tag storage) × page size
    ///
    /// App Memory is the anonymous (internal) pages less the purgeable ones
    /// an app has offered back; Wired Memory is `wire_count`; Compressed is
    /// what the compressor occupies (`compressor_page_count`). On a Mac with
    /// memory tagging (M5 and later) macOS reserves a 32nd of RAM for tags
    /// (`total_tag_storage_pages`), and Activity Monitor counts all of it as
    /// used; elsewhere, and on systems before the field existed, it is 0.
    /// File-backed and purgeable pages are Activity Monitor's "Cached Files"
    /// and, like free pages, are left out: macOS can reclaim them at once.
    ///
    /// Checked on an M5 Mac with 64 GiB against eight Activity Monitor
    /// readings of 43.6–44.1 GB, each taken right after it refreshed: within
    /// 0.2 GB, 0.02 GB on average. Without the tag storage it read 2 GiB low.
    public static func usedBytes(
        pageSize: UInt64,
        internalPages: UInt64,
        purgeablePages: UInt64,
        wiredPages: UInt64,
        compressorPages: UInt64,
        tagStoragePages: UInt64
    ) -> UInt64 {
        let appPages = internalPages > purgeablePages ? internalPages - purgeablePages : 0
        return (appPages + wiredPages + compressorPages + tagStoragePages) * pageSize
    }
}

/// One interface's byte counters as `getifaddrs` reports them in
/// `if_data`: 32 bits wide, so they wrap every 4 GiB (en0 on a busy Mac
/// several times a day).
public struct InterfaceCounters: Sendable, Equatable {
    public var received: UInt32
    public var sent: UInt32
    /// `ifi_lastchange` in microseconds: when the interface last changed
    /// state. An interface that is created anew (a USB or Thunderbolt
    /// adapter plugged in again) restarts its counters and gets a new one.
    public var lastChange: Int64

    public init(received: UInt32, sent: UInt32, lastChange: Int64) {
        self.received = received
        self.sent = sent
        self.lastChange = lastChange
    }

    /// Bytes moved since `earlier`, taken modulo 2^32 so that one wrap in
    /// between is counted right. nil when a counter went back and the
    /// interface changed state meanwhile: it was re-created and its
    /// counters started over, which a wrap would misread as up to 4 GiB.
    /// More than 4 GiB between two readings cannot be told apart from
    /// less; rounds are seconds apart while anyone looks at the rates.
    public func bytes(since earlier: InterfaceCounters) -> (received: UInt64, sent: UInt64)? {
        let wentBack = received < earlier.received || sent < earlier.sent
        if wentBack, lastChange != earlier.lastChange {
            return nil
        }
        return (UInt64(received &- earlier.received), UInt64(sent &- earlier.sent))
    }

    /// Bytes per second of every interface in both readings, by name. An
    /// interface that came or went in between is left out for the round.
    public static func rates(
        from before: [String: InterfaceCounters],
        to after: [String: InterfaceCounters],
        elapsed: Double
    ) -> [InterfaceRate] {
        guard elapsed > 0 else { return [] }
        return after.compactMap { device, now -> InterfaceRate? in
            guard let then = before[device], let moved = now.bytes(since: then) else { return nil }
            return InterfaceRate(
                device: device,
                receive: Int((Double(moved.received) / elapsed).rounded()),
                transmit: Int((Double(moved.sent) / elapsed).rounded())
            )
        }
        .sorted { $0.device < $1.device }
    }
}

/// One interface's traffic over a round, in bytes per second.
public struct InterfaceRate: Sendable, Equatable {
    public var device: String
    public var receive: Int
    public var transmit: Int

    public init(device: String, receive: Int, transmit: Int) {
        self.device = device
        self.receive = receive
        self.transmit = transmit
    }
}

/// The figures of this Mac that need no difference between rounds.
public struct SystemReading: Sendable, Equatable {
    public var hostname: String
    /// "macOS 27.0", as sw_vers would name it.
    public var release: String
    /// Logical CPUs (`hw.logicalcpu`).
    public var cores: Int?
    public var uptimeSeconds: Double
    public var load1: Double
    public var load5: Double
    public var load15: Double

    public init(hostname: String, release: String, cores: Int?, uptimeSeconds: Double, load1: Double, load5: Double, load15: Double) {
        self.hostname = hostname
        self.release = release
        self.cores = cores
        self.uptimeSeconds = uptimeSeconds
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
    }
}

/// One process as `proc_pidinfo(PROC_PIDTASKINFO)` reports it.
public struct ProcessSample: Sendable, Equatable {
    /// Accumulated CPU time (user + system) in Mach absolute time units.
    public var cpuTime: UInt64
    /// Resident memory.
    public var residentBytes: UInt64

    public init(cpuTime: UInt64, residentBytes: UInt64 = 0) {
        self.cpuTime = cpuTime
        self.residentBytes = residentBytes
    }
}

/// Every readable process by pid.
public typealias ProcessTimes = [Int32: ProcessSample]

/// A process's name and owner, read for the busiest few only.
public struct ProcessDetails: Sendable, Equatable {
    public var command: String
    public var user: String
    /// The executable, when the kernel tells it.
    public var path: String?

    public init(command: String, user: String, path: String? = nil) {
        self.command = command
        self.user = user
        self.path = path
    }
}

public enum ProcessCPU {
    public struct Share: Sendable, Equatable {
        public var pid: Int32
        /// Share of one core, so above 100 for a process on several cores.
        public var percent: Double

        public init(pid: Int32, percent: Double) {
            self.pid = pid
            self.percent = percent
        }
    }

    /// Processes by the CPU they used between two readings `elapsed`
    /// seconds apart, busiest first, at most `limit`. A pid missing from
    /// `before`, or whose time went back (the pid was reused), started
    /// inside the interval and counts whole. Ties go to the lower pid.
    public static func busiest(before: ProcessTimes, after: ProcessTimes, elapsed: Double, limit: Int) -> [Share] {
        guard elapsed > 0, limit > 0 else { return [] }
        let shares = after.map { pid, now -> Share in
            let then = before[pid].flatMap { $0.cpuTime <= now.cpuTime ? $0.cpuTime : nil } ?? 0
            return Share(pid: pid, percent: MachTime.seconds(now.cpuTime - then) / elapsed * 100)
        }
        return Array(shares.sorted { lhs, rhs in
            lhs.percent != rhs.percent ? lhs.percent > rhs.percent : lhs.pid < rhs.pid
        }.prefix(limit))
    }
}
