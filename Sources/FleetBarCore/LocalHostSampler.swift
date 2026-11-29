import Foundation
import os

/// Reads this Mac straight from its kernel (see `LiveLocalSource`). Closed
/// and popover rounds start no process at all. CPU and network are rates
/// against the previous round's counters, so the first round is a
/// baseline. Processes are read only in rounds that ask for them: this
/// user's own from libproc for the popover's card, and every user's from
/// setuid-root `/bin/ps`, at most every `listingInterval`, while This
/// Mac's detail window is on screen.
public final class LocalHostSampler: HostSampler {
    /// The busiest processes the card shows.
    public static let processLimit = 3
    /// A round that asks for processes without a recent reading of them
    /// reads them twice, this many seconds apart, instead of showing none.
    public static let processWarmup = 0.5
    /// A process reading older than this is not differenced: the use over
    /// a long gap (a pause, a slow interval) says little about now.
    public static let processBaselineLimit = 30.0
    /// The shortest time between two runs of `/bin/ps` for the detail
    /// window. Each run costs ps tens of milliseconds of CPU on a Mac with
    /// a thousand processes.
    public static let listingInterval = 5.0

    private struct Counters {
        var cpu: CPUTicks
        var cores: [CPUTicks]
        var interfaces: [String: InterfaceCounters]
        var time: Double
    }

    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "local")

    private let source: any LocalSource
    private var previous: Counters?
    private var processBaseline: (times: ProcessTimes, time: Double)?
    /// The last list of every user's processes and when it was read.
    private var listing: (table: ProcessTable, time: Double)?
    /// The disks' counters of the last visible round.
    private var diskBaseline: (counters: DiskCounters, time: Double)?
    /// This user's processes' disk counters of the last detail round.
    private var ioBaseline: (bytes: [Int32: DiskCounters], time: Double)?
    /// The busiest of this user's processes by disk traffic a detail window
    /// lists.
    public static let processIOLimit = 10

    public init(source: any LocalSource = LiveLocalSource()) {
        self.source = source
    }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        // The popover or the detail window shows the disks, the battery,
        // the GPU and the interface; closed rounds read none of them.
        let visible = request.processes || request.detail
        if visible {
            primeDisks()
        } else {
            diskBaseline = nil
        }
        var own: ProcessTable?
        if !request.processes {
            processBaseline = nil
        } else if previous == nil {
            // A baseline round: the next one differences these.
            processBaseline = (source.processTimes(), source.now())
        } else {
            own = await ownProcesses(full: request.detail)
        }
        var table = own
        if request.detail {
            table = await allProcesses() ?? own
        } else {
            listing = nil
        }
        let gpus = visible ? source.gpus() : []
        let diskIO = visible ? diskRates() : nil
        let processIO = request.detail ? processDiskRates() : []
        if !request.detail { ioBaseline = nil }

        guard let cpu = source.cpuTicks(), let memory = source.memory() else {
            Self.logger.error("This Mac's CPU or memory statistics could not be read")
            return .empty
        }
        let counters = Counters(cpu: cpu, cores: source.coreTicks(), interfaces: source.interfaceCounters(), time: source.now())
        let last = previous
        previous = counters
        guard let last else { return .baseline }
        let elapsed = counters.time - last.time
        guard elapsed > 0, let cpuPercent = cpu.busyPercent(since: last.cpu) else { return .baseline }

        let rates = InterfaceCounters.rates(from: last.interfaces, to: counters.interfaces, elapsed: elapsed)
        let network = NetworkFilter.totals(rates: rates)
        let coreUsage = counters.cores.count == last.cores.count
            ? zip(counters.cores, last.cores).map { now, then in now.busyPercent(since: then) ?? 0 }
            : []
        let system = source.system()
        let date = Date()
        var reading = HostReading(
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
            topProcesses: Array((own?.byCPU ?? []).prefix(Self.processLimit)),
            date: date,
            cpuBreakdown: cpu.breakdown(since: last.cpu),
            coreUsage: coreUsage,
            memoryBreakdown: memory.breakdown,
            interfaces: rates.map {
                InterfaceTraffic(device: $0.device, receive: $0.receive, transmit: $0.transmit, isPhysical: NetworkFilter.isPhysical($0.device))
            },
            processTable: table,
            gpus: gpus
        )
        reading.coreLevels = source.coreLevels()
        if visible {
            reading.diskIO = diskIO
            reading.battery = source.battery()
            reading.primaryInterface = source.primaryInterface()
        }
        reading.processIO = processIO
        return .reading(reading)
    }

    /// This user's busiest processes by disk traffic since the last detail
    /// round; none in the first.
    private func processDiskRates() -> [ProcessIOUsage] {
        let bytes = source.processDiskBytes()
        let now = source.now()
        defer { ioBaseline = (bytes, now) }
        guard let baseline = ioBaseline else { return [] }
        let elapsed = now - baseline.time
        guard elapsed >= 0.2, elapsed <= Self.processBaselineLimit else { return [] }
        let rates = bytes.compactMap { pid, now -> (pid: Int32, read: Double, write: Double)? in
            // A pid missing before, or whose counters went back (reused),
            // started inside the interval.
            let then = baseline.bytes[pid].flatMap { $0.read <= now.read && $0.written <= now.written ? $0 : nil } ?? DiskCounters(read: 0, written: 0)
            let read = Double(now.read - then.read) / elapsed
            let write = Double(now.written - then.written) / elapsed
            return read + write > 0 ? (pid, read, write) : nil
        }
        return rates.sorted { ($0.read + $0.write, -$0.pid) > ($1.read + $1.write, -$1.pid) }
            .prefix(Self.processIOLimit)
            .compactMap { rate in
                source.processDetails(pid: rate.pid).map {
                    ProcessIOUsage(pid: Int(rate.pid), command: $0.command, readBytesPerSecond: rate.read, writeBytesPerSecond: rate.write)
                }
            }
    }

    /// The first visible round reads the disks' counters before its other
    /// work, so it can already show a rate (over the processes' warm-up).
    private func primeDisks() {
        guard diskBaseline == nil, let counters = source.diskCounters() else { return }
        diskBaseline = (counters, source.now())
    }

    /// The disks' rates since the last reading of their counters, which
    /// becomes this one. None over less than a fifth of a second, or over a
    /// gap long enough that the rate would say little about now.
    private func diskRates() -> DiskIO? {
        guard let counters = source.diskCounters() else {
            diskBaseline = nil
            return nil
        }
        let now = source.now()
        defer { diskBaseline = (counters, now) }
        guard let baseline = diskBaseline else { return nil }
        let elapsed = now - baseline.time
        guard elapsed >= 0.2, elapsed <= Self.processBaselineLimit else { return nil }
        return DiskIO.between(baseline.counters, counters, elapsed: elapsed)
    }

    /// This user's processes since the last reading of them, which becomes
    /// this one: the busiest by CPU and, for a detail window (`full`), the
    /// largest by resident memory, a table's rows of each. The popover's
    /// card shows the busiest three, so only they are named then. Without a
    /// recent reading it takes one and waits `processWarmup` first.
    private func ownProcesses(full: Bool) async -> ProcessTable {
        if let baseline = processBaseline, source.now() - baseline.time > Self.processBaselineLimit {
            processBaseline = nil
        }
        if processBaseline == nil {
            processBaseline = (source.processTimes(), source.now())
            await source.sleep(seconds: Self.processWarmup)
        }
        let baseline = processBaseline ?? ([:], source.now())
        let times = source.processTimes()
        let now = source.now()
        processBaseline = (times, now)
        // A few spare in case one of them exits before its name is read.
        let limit = full ? ProcessTable.limit : Self.processLimit
        let busiest = ProcessCPU.busiest(before: baseline.times, after: times, elapsed: now - baseline.time, limit: limit + 3)
        let shares = Dictionary(uniqueKeysWithValues: busiest.map { ($0.pid, $0.percent) })
        let largest = full ? times.sorted { ($0.value.residentBytes, $1.key) > ($1.value.residentBytes, $0.key) }.prefix(limit + 3).map(\.key) : []

        var details: [Int32: ProcessDetails] = [:]
        func usage(_ pid: Int32) -> ProcessUsage? {
            guard let sample = times[pid] else { return nil }
            if details[pid] == nil { details[pid] = source.processDetails(pid: pid) }
            guard let detail = details[pid] else { return nil }
            return ProcessUsage(
                pid: Int(pid),
                command: detail.command,
                user: detail.user,
                cpuPercent: shares[pid] ?? 0,
                residentBytes: Double(sample.residentBytes),
                commandLine: detail.path
            )
        }
        return ProcessTable(
            byCPU: Array(busiest.lazy.compactMap { usage($0.pid) }.prefix(limit)),
            byMemory: Array(largest.lazy.compactMap { usage($0) }.prefix(limit)),
            date: Date(),
            allUsers: false
        )
    }

    /// Every user's processes from `/bin/ps`, read again only after
    /// `listingInterval`; nil when ps could not run.
    private func allProcesses() async -> ProcessTable? {
        if let listing, source.now() - listing.time < Self.listingInterval {
            return listing.table
        }
        guard let output = await source.listAllProcesses() else { return listing?.table }
        let processes = ProcessListParser.parse(output)
        guard !processes.isEmpty else { return listing?.table }
        let table = ProcessTable(processes: processes, date: Date(), allUsers: true)
        listing = (table, source.now())
        return table
    }
}
