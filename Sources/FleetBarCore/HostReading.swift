import Foundation
import MachineStatus

/// What FleetBar shows of one `ServerStatus`, derived once per round off
/// the main actor and sent across as a value.
public struct HostReading: Sendable, Equatable {
    public var hostname: String
    public var release: String
    /// "Linux" or "Darwin", as `uname -s` said.
    public var kernel: String?
    public var uptimeSeconds: Double
    /// Whole-machine CPU use, 0-100.
    public var cpuPercent: Double
    /// Logical CPUs; nil until known.
    public var cores: Int?
    public var load1: Double
    public var load5: Double
    public var load15: Double
    public var memoryUsedBytes: Double
    public var memoryTotalBytes: Double
    public var swapUsedBytes: Double
    public var swapTotalBytes: Double
    /// Disks worth showing, main disk first.
    public var disks: [DiskUsage]
    /// Summed over physical interfaces; nil when the round read no network.
    public var receiveBytesPerSecond: Int?
    public var transmitBytesPerSecond: Int?
    /// The busiest processes by CPU, at most three, for the card.
    public var topProcesses: [ProcessUsage]
    /// When the round finished.
    public var date: Date

    // The detail window's figures; empty where a platform has none.
    public var cpuBreakdown: CPUBreakdown?
    /// Busy percent of each logical CPU.
    public var coreUsage: [Double]
    public var memoryBreakdown: MemoryBreakdown?
    /// Every interface, physical or not.
    public var interfaces: [InterfaceTraffic]
    /// Only in rounds that asked for processes.
    public var processTable: ProcessTable?
    /// Only in rounds of an open popover or detail window (and NVIDIA
    /// servers, which MachineStatus asks every round).
    public var gpus: [GPUReading]

    // Read only while the popover or the host's detail window is open.
    /// The CPU's performance levels (Apple silicon), fastest first.
    public var coreLevels: [CoreLevel] = []
    /// Nil in a round without a baseline to take rates against.
    public var diskIO: DiskIO?
    /// This Mac's battery, when it has one.
    public var battery: BatteryReading?
    public var primaryInterface: PrimaryInterface?

    // Read only while the host's detail window is open, by an agent (a
    // server's) or This Mac's sampler.
    /// Temperatures that read without root.
    public var temperatures: [TemperatureReading] = []
    /// This user's busiest processes by disk traffic.
    public var processIO: [ProcessIOUsage] = []

    public init(
        hostname: String,
        release: String,
        kernel: String?,
        uptimeSeconds: Double,
        cpuPercent: Double,
        cores: Int?,
        load1: Double,
        load5: Double,
        load15: Double,
        memoryUsedBytes: Double,
        memoryTotalBytes: Double,
        swapUsedBytes: Double,
        swapTotalBytes: Double,
        disks: [DiskUsage],
        receiveBytesPerSecond: Int?,
        transmitBytesPerSecond: Int?,
        topProcesses: [ProcessUsage],
        date: Date,
        cpuBreakdown: CPUBreakdown? = nil,
        coreUsage: [Double] = [],
        memoryBreakdown: MemoryBreakdown? = nil,
        interfaces: [InterfaceTraffic] = [],
        processTable: ProcessTable? = nil,
        gpus: [GPUReading] = []
    ) {
        self.hostname = hostname
        self.release = release
        self.kernel = kernel
        self.uptimeSeconds = uptimeSeconds
        self.cpuPercent = cpuPercent
        self.cores = cores
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.disks = disks
        self.receiveBytesPerSecond = receiveBytesPerSecond
        self.transmitBytesPerSecond = transmitBytesPerSecond
        self.topProcesses = topProcesses
        self.date = date
        self.cpuBreakdown = cpuBreakdown
        self.coreUsage = coreUsage
        self.memoryBreakdown = memoryBreakdown
        self.interfaces = interfaces
        self.processTable = processTable
        self.gpus = gpus
    }

    /// From one round of MachineStatus, which keeps memory in kB and the
    /// used share as a fraction.
    public init(status: ServerStatus, kernel: String?, cores: Int?, date: Date) {
        let memoryTotal = status.memory.memTotal * 1024
        let network = NetworkFilter.totals(status.network.elements)
        let isLinux = kernel == "Linux"
        let summary = status.processor.summary
        let processes = status.processes.byCPU.map(ProcessUsage.init)
        self.init(
            hostname: status.system.hostname,
            release: status.system.releaseName,
            kernel: kernel,
            uptimeSeconds: status.system.uptimeSec,
            cpuPercent: Double(status.processor.summary.sumUsed),
            cores: cores,
            load1: Self.roundedLoad(Double(status.system.load1)),
            load5: Self.roundedLoad(Double(status.system.load5)),
            load15: Self.roundedLoad(Double(status.system.load15)),
            memoryUsedBytes: status.memory.phyUsed * memoryTotal,
            memoryTotalBytes: memoryTotal,
            swapUsedBytes: max(0, status.memory.swapTotal - status.memory.swapFree) * 1024,
            swapTotalBytes: status.memory.swapTotal * 1024,
            disks: DiskFilter.disks(status.fileSystem.elements),
            receiveBytesPerSecond: network?.receive,
            transmitBytesPerSecond: network?.transmit,
            topProcesses: Array(processes.prefix(3)),
            date: date,
            cpuBreakdown: CPUBreakdown(
                user: Double(summary.sumUser),
                system: Double(summary.sumSystem),
                ioWait: isLinux ? Double(summary.sumIOWait) : nil,
                nice: isLinux ? Double(summary.sumNice) : nil
            ),
            coreUsage: status.processor.cores.map { Double($0.sumUsed) },
            memoryBreakdown: Self.memoryBreakdown(status.memory, isLinux: isLinux),
            interfaces: status.network.elements.map {
                InterfaceTraffic(device: $0.device, receive: $0.rxBytesPerSec, transmit: $0.txBytesPerSec, isPhysical: NetworkFilter.isPhysical($0.device))
            },
            processTable: processes.isEmpty ? nil : ProcessTable(
                byCPU: processes,
                byMemory: status.processes.byMemory.map(ProcessUsage.init),
                date: date,
                allUsers: true
            ),
            gpus: status.graphics?.units.map(GPUReading.init) ?? []
        )
    }

    /// MachineStatus keeps kB. Linux reports buffers, cache and
    /// MemAvailable; a Mac over SSH what vm_stat gives (cached, free).
    static func memoryBreakdown(_ memory: ServerStatus.MemoryInfo, isLinux: Bool) -> MemoryBreakdown? {
        guard memory.memTotal > 0 else { return nil }
        let total = memory.memTotal * 1024
        var parts = [MemoryBreakdown.Part(kind: .used, bytes: memory.phyUsed * total)]
        if isLinux {
            parts.append(.init(kind: .buffers, bytes: memory.memBuffers * 1024))
            parts.append(.init(kind: .cached, bytes: memory.memCached * 1024))
            if let available = memory.memAvailable {
                parts.append(.init(kind: .available, bytes: available * 1024))
            }
        } else {
            parts.append(.init(kind: .cached, bytes: memory.memCached * 1024))
        }
        parts.append(.init(kind: .free, bytes: memory.memFree * 1024))
        return MemoryBreakdown(parts: parts)
    }

    /// Load over logical CPUs: above 1 means work is waiting.
    public var loadPerCore: Double? {
        guard let cores, cores > 0 else { return nil }
        return load1 / Double(cores)
    }

    /// The kind of each logical CPU, when the levels account for every
    /// per-core value; empty otherwise.
    public var coreKinds: [CoreKind] {
        let kinds = CoreLevels.kinds(coreLevels)
        return kinds.count == coreUsage.count ? kinds : []
    }

    public var memoryFraction: Double {
        memoryTotalBytes > 0 ? min(1, memoryUsedBytes / memoryTotalBytes) : 0
    }

    /// Two decimals, all `uptime` prints.
    public static func roundedLoad(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }
}

public struct ProcessUsage: Sendable, Equatable, Identifiable {
    public var pid: Int
    /// A name a person can recognise (see `ProcessName`).
    public var command: String
    public var user: String
    /// Share of one core, so it can pass 100 on a multi-core machine.
    public var cpuPercent: Double
    /// Resident memory (RSS).
    public var residentBytes: Double?
    /// Share of physical memory, as ps reports it.
    public var memoryPercent: Double?
    /// The full command line, where it was read.
    public var commandLine: String?
    /// Seconds since the process started.
    public var elapsedSeconds: Double?

    public var id: Int { pid }

    public init(
        pid: Int,
        command: String,
        user: String,
        cpuPercent: Double,
        residentBytes: Double? = nil,
        memoryPercent: Double? = nil,
        commandLine: String? = nil,
        elapsedSeconds: Double? = nil
    ) {
        self.pid = pid
        self.command = command
        self.user = user
        self.cpuPercent = cpuPercent
        self.residentBytes = residentBytes
        self.memoryPercent = memoryPercent
        self.commandLine = commandLine
        self.elapsedSeconds = elapsedSeconds
    }

    init(_ process: ServerStatus.TopProcess) {
        self.init(
            pid: process.pid,
            command: process.command,
            user: process.user,
            cpuPercent: process.cpuPercent ?? 0,
            residentBytes: process.residentKB.map { $0 * 1024 },
            memoryPercent: process.memoryPercent
        )
    }
}

extension GPUReading {
    /// An NVIDIA card as MachineStatus reads nvidia-smi (memory in MiB).
    init(_ unit: ServerStatus.SingleGraphicsInfo) {
        self.init(
            name: unit.name,
            vendor: .nvidia,
            deviceUtilization: Double(unit.utilization.gpu_util),
            memoryUsedBytes: Double(unit.memory.used) * 1_048_576,
            memoryLimitBytes: Double(unit.memory.total) * 1_048_576
        )
    }
}

/// The result of one round, as it crosses from a host's loop to whoever
/// shows it.
public enum RoundResult: Sendable, Equatable {
    case reading(HostReading)
    case baseline
    case empty

    public var outcome: RoundOutcome {
        switch self {
        case .reading: .status
        case .baseline: .baseline
        case .empty: .empty
        }
    }
}

/// Samples one round with `sampler` and derives what FleetBar shows.
///
/// `cores` caches the logical CPU count for the connection: Linux reports
/// one row per core, Darwin none, so on a Mac it is asked for once with
/// sysctl through the same runner. An empty round means the connection is
/// gone (or the host was replaced), so the sampler's statics and counter
/// baseline and the cached count are dropped; the next good round is a
/// baseline on whatever answers then.
public func sampleRound(
    _ sampler: ServerStatusSampler,
    cores: inout Int?,
    runner: ServerStatusSampler.Runner,
    now: @Sendable () -> Date = { Date() }
) async -> RoundResult {
    switch await sampler.sample(with: runner) {
    case .empty:
        sampler.resetConnection()
        cores = nil
        return .empty
    case .baseline:
        return .baseline
    case let .status(status):
        if !status.processor.cores.isEmpty {
            cores = status.processor.cores.count
        } else if cores == nil, sampler.kernelName == "Darwin" {
            let output = await runner("/usr/sbin/sysctl -n hw.logicalcpu")
            cores = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 ? $0 : nil }
        }
        return .reading(HostReading(status: status, kernel: sampler.kernelName, cores: cores, date: now()))
    }
}
