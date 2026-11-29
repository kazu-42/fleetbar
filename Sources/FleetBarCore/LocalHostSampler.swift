import Foundation
import os

/// Reads this Mac straight from its kernel (see `LiveLocalSource`): no
/// shell, no ps, no child process in any round. CPU and network are rates
/// against the previous round's counters, so the first round is a
/// baseline. The busiest processes are read only in rounds that ask for
/// them; closed rounds never list a process.
public final class LocalHostSampler: HostSampler {
    /// The busiest processes shown.
    public static let processLimit = 3
    /// A round that asks for processes without a recent reading of them
    /// reads them twice, this many seconds apart, instead of showing none.
    public static let processWarmup = 0.5
    /// A process reading older than this is not differenced: the use over
    /// a long gap (a pause, a slow interval) says little about now.
    public static let processBaselineLimit = 30.0

    private struct Counters {
        var cpu: CPUTicks
        var interfaces: [String: InterfaceCounters]
        var time: Double
    }

    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "local")

    private let source: any LocalSource
    private var previous: Counters?
    private var processBaseline: (times: ProcessTimes, time: Double)?

    public init(source: any LocalSource = LiveLocalSource()) {
        self.source = source
    }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        var processes: [ProcessUsage] = []
        if !request.processes {
            processBaseline = nil
        } else if previous == nil {
            // A baseline round: the next one differences these.
            processBaseline = (source.processTimes(), source.now())
        } else {
            processes = await busiestProcesses()
        }

        guard let cpu = source.cpuTicks(), let memory = source.memory() else {
            Self.logger.error("This Mac's CPU or memory statistics could not be read")
            return .empty
        }
        let counters = Counters(cpu: cpu, interfaces: source.interfaceCounters(), time: source.now())
        let last = previous
        previous = counters
        guard let last else { return .baseline }
        let elapsed = counters.time - last.time
        guard elapsed > 0, let cpuPercent = cpu.busyPercent(since: last.cpu) else { return .baseline }

        let network = NetworkFilter.totals(
            rates: InterfaceCounters.rates(from: last.interfaces, to: counters.interfaces, elapsed: elapsed)
        )
        let system = source.system()
        return .reading(HostReading(
            hostname: system.hostname,
            release: system.release,
            kernel: "Darwin",
            uptimeSeconds: system.uptimeSeconds,
            cpuPercent: cpuPercent,
            cores: system.cores,
            load1: HostReading.roundedLoad(system.load1),
            load5: HostReading.roundedLoad(system.load5),
            load15: HostReading.roundedLoad(system.load15),
            memoryUsedBytes: Double(memory.usedBytes),
            memoryTotalBytes: Double(memory.totalBytes),
            swapUsedBytes: Double(memory.swapUsedBytes),
            swapTotalBytes: Double(memory.swapTotalBytes),
            disks: DiskFilter.shown(source.disks()),
            receiveBytesPerSecond: network?.receive,
            transmitBytesPerSecond: network?.transmit,
            topProcesses: processes,
            date: Date()
        ))
    }

    /// The busiest processes since the last reading of them, which becomes
    /// this one. Without a recent reading it takes one and waits
    /// `processWarmup` first.
    private func busiestProcesses() async -> [ProcessUsage] {
        if let baseline = processBaseline, source.now() - baseline.time > Self.processBaselineLimit {
            processBaseline = nil
        }
        if processBaseline == nil {
            processBaseline = (source.processTimes(), source.now())
            await source.sleep(seconds: Self.processWarmup)
        }
        guard let baseline = processBaseline else { return [] }
        let times = source.processTimes()
        let now = source.now()
        processBaseline = (times, now)
        // A few spare in case one of them exits before its name is read.
        let busiest = ProcessCPU.busiest(
            before: baseline.times,
            after: times,
            elapsed: now - baseline.time,
            limit: Self.processLimit + 3
        )
        var processes: [ProcessUsage] = []
        for share in busiest where processes.count < Self.processLimit {
            guard let details = source.processDetails(pid: share.pid) else { continue }
            processes.append(ProcessUsage(pid: Int(share.pid), command: details.command, user: details.user, cpuPercent: share.percent))
        }
        return processes
    }
}
