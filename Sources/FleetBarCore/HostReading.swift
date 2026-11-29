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
    /// The busiest processes by CPU, at most three.
    public var topProcesses: [ProcessUsage]
    /// When the round finished.
    public var date: Date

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
        date: Date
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
    }

    /// From one round of MachineStatus, which keeps memory in kB and the
    /// used share as a fraction.
    public init(status: ServerStatus, kernel: String?, cores: Int?, date: Date) {
        let memoryTotal = status.memory.memTotal * 1024
        let network = NetworkFilter.totals(status.network.elements)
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
            topProcesses: status.processes.byCPU.prefix(3).map(ProcessUsage.init),
            date: date
        )
    }

    /// Load over logical CPUs: above 1 means work is waiting.
    public var loadPerCore: Double? {
        guard let cores, cores > 0 else { return nil }
        return load1 / Double(cores)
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
    public var command: String
    public var user: String
    /// Share of one core, so it can pass 100 on a multi-core machine.
    public var cpuPercent: Double

    public var id: Int { pid }

    public init(pid: Int, command: String, user: String, cpuPercent: Double) {
        self.pid = pid
        self.command = command
        self.user = user
        self.cpuPercent = cpuPercent
    }

    init(_ process: ServerStatus.TopProcess) {
        self.init(pid: process.pid, command: process.command, user: process.user, cpuPercent: process.cpuPercent ?? 0)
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
