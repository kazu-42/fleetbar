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

    public init(status: ServerStatus, kernel: String?, cores: Int?, date: Date) {
        hostname = status.system.hostname
        release = status.system.releaseName
        self.kernel = kernel
        uptimeSeconds = status.system.uptimeSec
        cpuPercent = Double(status.processor.summary.sumUsed)
        self.cores = cores
        load1 = Self.rounded(status.system.load1)
        load5 = Self.rounded(status.system.load5)
        load15 = Self.rounded(status.system.load15)
        // MachineStatus keeps memory in kB; phyUsed is the used fraction.
        memoryTotalBytes = status.memory.memTotal * 1024
        memoryUsedBytes = status.memory.phyUsed * memoryTotalBytes
        swapTotalBytes = status.memory.swapTotal * 1024
        swapUsedBytes = max(0, status.memory.swapTotal - status.memory.swapFree) * 1024
        disks = DiskFilter.disks(status.fileSystem.elements)
        let network = NetworkFilter.totals(status.network.elements)
        receiveBytesPerSecond = network?.receive
        transmitBytesPerSecond = network?.transmit
        topProcesses = status.processes.byCPU.prefix(3).map(ProcessUsage.init)
        self.date = date
    }

    /// Load over logical CPUs: above 1 means work is waiting.
    public var loadPerCore: Double? {
        guard let cores, cores > 0 else { return nil }
        return load1 / Double(cores)
    }

    public var memoryFraction: Double {
        memoryTotalBytes > 0 ? min(1, memoryUsedBytes / memoryTotalBytes) : 0
    }

    /// Load averages arrive as Float; two decimals is all `uptime` prints.
    private static func rounded(_ value: Float) -> Double {
        (Double(value) * 100).rounded() / 100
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

/// The loop that owns one host's sampler. It runs a round each time
/// `triggers` yields and hands the result to `deliver`, until the stream
/// ends or the task is cancelled. The sampler and the core count stay
/// local to this loop, which calls them serially, as the sampler requires;
/// only `Sendable` results leave it.
public func runHostLoop(
    runner: @escaping ServerStatusSampler.Runner,
    triggers: AsyncStream<Void>,
    deliver: @escaping @Sendable (RoundResult) async -> Void
) async {
    let sampler = ServerStatusSampler()
    var cores: Int?
    for await _ in triggers {
        let result = await sampleRound(sampler, cores: &cores, runner: runner)
        if Task.isCancelled { break }
        await deliver(result)
    }
}
