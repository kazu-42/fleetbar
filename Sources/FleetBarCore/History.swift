import Foundation

/// A fixed-capacity buffer that drops its oldest element when full.
public struct RingBuffer<Element> {
    public let capacity: Int
    private var storage: [Element] = []
    /// Where the oldest element sits once the buffer is full.
    private var head = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    public mutating func append(_ element: Element) {
        if storage.count < capacity {
            storage.append(element)
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }

    /// Oldest first.
    public var elements: [Element] {
        Array(storage[head...] + storage[..<head])
    }

    public var last: Element? {
        guard !storage.isEmpty else { return nil }
        return storage[(head + storage.count - 1) % storage.count]
    }

    /// The newest `count` elements, oldest first.
    public func suffix(_ count: Int) -> [Element] {
        Array(elements.suffix(count))
    }
}

extension RingBuffer: Sendable where Element: Sendable {}

/// The time ranges the detail window's charts show.
public enum HistoryRange: Int, CaseIterable, Sendable, Identifiable {
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case hour = 3_600
    case day = 86_400
    case week = 604_800

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }

    public var label: String {
        switch self {
        case .fiveMinutes: "5分"
        case .fifteenMinutes: "15分"
        case .hour: "1時間"
        case .day: "24時間"
        case .week: "7日"
        }
    }

    /// The buckets a range draws: none for the rounds themselves (up to an
    /// hour), a minute's for a day, ten minutes' for a week.
    public var tier: HistoryTier? {
        switch self {
        case .fiveMinutes, .fifteenMinutes, .hour: nil
        case .day: .minute
        case .week: .tenMinutes
        }
    }

    /// The range has the rounds' process lists behind it: the leak check
    /// and the change over the range need them.
    public var hasProcessSamples: Bool { tier == nil }
}

/// One round in a host's history: the chart values, or only whether the
/// host answered and how long the round took.
public struct HistorySample: Sendable, Equatable {
    /// When the round finished.
    public var date: Date
    /// The host answered (a reading or a baseline).
    public var answered: Bool
    /// Seconds the round took.
    public var roundTrip: Double
    public var cpu: Double?
    public var cpuUser: Double?
    public var cpuSystem: Double?
    public var cpuIOWait: Double?
    public var cpuNice: Double?
    public var load1: Double?
    public var load5: Double?
    public var load15: Double?
    public var memoryUsed: Double?
    public var memoryTotal: Double?
    public var swapUsed: Double?
    /// Bytes per second over the physical interfaces.
    public var receive: Double?
    public var transmit: Double?
    /// Percent, the busiest GPU's device utilisation.
    public var gpu: Double?
    public var gpuMemory: Double?
    /// Bytes per second over every disk.
    public var diskRead: Double?
    public var diskWrite: Double?
    /// Temperatures by "chip/label", from a round that read them.
    public var temperatures: [String: Double] = [:]
    /// Seconds since the host's previous round, when it came in this run of
    /// FleetBar and at most `HistorySeries.longestSpacing` before.
    public var spacing: Double?
    /// This Mac's way out in this round (`LocalLink.verdict`): true up,
    /// false down, nil no data; nil for a server.
    public var link: Bool?

    public init(date: Date, answered: Bool, roundTrip: Double) {
        self.date = date
        self.answered = answered
        self.roundTrip = roundTrip
    }

    public init(report: RoundReport) {
        let finished = report.started.addingTimeInterval(report.duration)
        self.init(date: finished, answered: report.result != .empty, roundTrip: report.duration)
        guard case let .reading(reading) = report.result else { return }
        date = reading.date
        cpu = reading.cpuPercent
        cpuUser = reading.cpuBreakdown?.user
        cpuSystem = reading.cpuBreakdown?.system
        cpuIOWait = reading.cpuBreakdown?.ioWait
        cpuNice = reading.cpuBreakdown?.nice
        load1 = reading.load1
        load5 = reading.load5
        load15 = reading.load15
        memoryUsed = reading.memoryUsedBytes
        memoryTotal = reading.memoryTotalBytes
        swapUsed = reading.swapUsedBytes
        receive = reading.receiveBytesPerSecond.map(Double.init)
        transmit = reading.transmitBytesPerSecond.map(Double.init)
        let gpu = reading.gpus.max { ($0.deviceUtilization ?? 0) < ($1.deviceUtilization ?? 0) }
        self.gpu = gpu?.deviceUtilization
        gpuMemory = gpu?.memoryUsedBytes
        diskRead = reading.diskIO?.readBytesPerSecond
        diskWrite = reading.diskIO?.writeBytesPerSecond
        for sensor in reading.temperatures {
            temperatures[sensor.chip + "/" + sensor.label] = sensor.celsius
        }
    }

    /// The values a bucket takes from this round.
    public var bucketValues: [(HistorySeries, Double)] {
        var values: [(HistorySeries, Double)] = []
        func add(_ series: HistorySeries, _ value: Double?) {
            if let value, value.isFinite { values.append((series, value)) }
        }
        add(.cpu, cpu)
        add(.cpuUser, cpuUser)
        add(.cpuSystem, cpuSystem)
        add(.cpuIOWait, cpuIOWait)
        add(.cpuNice, cpuNice)
        add(.load1, load1)
        add(.load5, load5)
        add(.load15, load15)
        add(.memoryUsed, memoryUsed)
        add(.memoryTotal, memoryTotal)
        add(.swapUsed, swapUsed)
        add(.receive, receive)
        add(.transmit, transmit)
        add(.gpu, gpu)
        add(.gpuMemory, gpuMemory)
        add(.diskRead, diskRead)
        add(.diskWrite, diskWrite)
        if answered { add(.roundTrip, roundTrip) }
        add(.roundSpacing, spacing)
        add(.link, link.map { $0 ? 1 : 0 })
        return values
    }

    /// At most `maxPoints` samples for a chart: consecutive samples are
    /// averaged in buckets. A bucket counts as answered only if every round
    /// in it was, and keeps its slowest round, so drops and slow periods
    /// survive.
    public static func downsample(_ samples: [HistorySample], maxPoints: Int) -> [HistorySample] {
        guard maxPoints > 0, samples.count > maxPoints else { return samples }
        let size = Int((Double(samples.count) / Double(maxPoints)).rounded(.up))
        return stride(from: 0, to: samples.count, by: size).map { start in
            let bucket = samples[start ..< min(start + size, samples.count)]
            var merged = HistorySample(
                date: bucket.last!.date,
                answered: bucket.allSatisfy(\.answered),
                roundTrip: bucket.map(\.roundTrip).max() ?? 0
            )
            func mean(_ value: KeyPath<HistorySample, Double?>) -> Double? {
                let values = bucket.compactMap { $0[keyPath: value] }
                return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            }
            merged.cpu = mean(\.cpu)
            merged.cpuUser = mean(\.cpuUser)
            merged.cpuSystem = mean(\.cpuSystem)
            merged.cpuIOWait = mean(\.cpuIOWait)
            merged.cpuNice = mean(\.cpuNice)
            merged.load1 = mean(\.load1)
            merged.load5 = mean(\.load5)
            merged.load15 = mean(\.load15)
            merged.memoryUsed = mean(\.memoryUsed)
            merged.memoryTotal = mean(\.memoryTotal)
            merged.swapUsed = mean(\.swapUsed)
            merged.receive = mean(\.receive)
            merged.transmit = mean(\.transmit)
            merged.gpu = mean(\.gpu)
            merged.gpuMemory = mean(\.gpuMemory)
            merged.diskRead = mean(\.diskRead)
            merged.diskWrite = mean(\.diskWrite)
            return merged
        }
    }
}

/// A process as the leak check follows it: the same pid running the same
/// command. A restarted process is a new one.
public struct ProcessKey: Sendable, Hashable {
    public var pid: Int
    public var command: String

    public init(pid: Int, command: String) {
        self.pid = pid
        self.command = command
    }
}

/// The resident memory of the processes one round listed.
public struct ProcessMemorySample: Sendable, Equatable {
    public var date: Date
    public var residentBytes: [ProcessKey: Double]

    public init(date: Date, residentBytes: [ProcessKey: Double]) {
        self.date = date
        self.residentBytes = residentBytes
    }
}

/// Bytes an interface moved since FleetBar started.
public struct InterfaceTotal: Sendable, Equatable {
    public var received: Double
    public var sent: Double

    public init(received: Double = 0, sent: Double = 0) {
        self.received = received
        self.sent = sent
    }
}

/// One host's rounds while the app runs, so charts have data the moment a
/// detail window opens. Bounded: `capacity` rounds is an hour at the open
/// interval (more while the popover is closed). Behind them, the same
/// rounds in buckets: a minute's for a day and ten minutes' for a week,
/// kept on disk by `HistoryStore` so a relaunch keeps them.
public struct HostHistory: Sendable {
    public static let capacity = 1_200

    public private(set) var samples = RingBuffer<HistorySample>(capacity: capacity)
    public private(set) var tracks: [BucketTrack] = HistoryTier.allCases.map(BucketTrack.init)
    /// A server recorder's ten-minute buckets, beside FleetBar's own: what
    /// a chart draws where FleetBar has no rounds (`ChartBuckets.chart`).
    public private(set) var recorded = BucketTrack(tier: .tenMinutes)
    public private(set) var processMemory = RingBuffer<ProcessMemorySample>(capacity: capacity)
    public private(set) var interfaceTotals: [String: InterfaceTotal] = [:]
    private var lastReading: Date?
    private var lastProcessTable: Date?

    public init() {}

    /// Keeps one round; returns the buckets it closed (or, for a round older
    /// than the open buckets, the part it added), to be written to disk.
    @discardableResult
    /// Keeps a round; returns the history buckets it closed, to be written.
    /// `continuous`: the round follows the host's previous one without a
    /// pause of the app in between (a pause makes the stretch before it a
    /// gap, however short). `link`: This Mac's way out in the round.
    public mutating func record(_ report: RoundReport, continuous: Bool = true, link: Bool? = nil) -> [HistoryBucket] {
        var sample = HistorySample(report: report)
        sample.link = link
        if continuous, let previous = samples.last?.date {
            let spacing = sample.date.timeIntervalSince(previous)
            if spacing > 0, spacing <= HistorySeries.longestSpacing {
                sample.spacing = spacing
            }
        }
        samples.append(sample)
        var closed: [HistoryBucket] = []
        let values = sample.bucketValues
        for index in tracks.indices {
            closed += tracks[index].add(date: sample.date, answered: sample.answered, values: values, sensors: sample.temperatures)
        }
        record(reading: report)
        return closed
    }

    private mutating func record(reading report: RoundReport) {
        guard case let .reading(reading) = report.result else { return }
        // Rates times the time since the last reading: after a gap the
        // rates are averages over it, so the product is still the bytes.
        if let lastReading {
            let elapsed = max(0, reading.date.timeIntervalSince(lastReading))
            for interface in reading.interfaces {
                var total = interfaceTotals[interface.device, default: InterfaceTotal()]
                total.received += Double(interface.receive) * elapsed
                total.sent += Double(interface.transmit) * elapsed
                interfaceTotals[interface.device] = total
            }
        }
        lastReading = reading.date
        // A process list read once and shown for several rounds (This Mac's
        // ps) is one sample, not several.
        if let table = reading.processTable, table.date != lastProcessTable {
            lastProcessTable = table.date
            var resident: [ProcessKey: Double] = [:]
            for process in table.byMemory + table.byCPU {
                guard let bytes = process.residentBytes else { continue }
                resident[ProcessKey(pid: process.pid, command: process.command)] = bytes
            }
            if !resident.isEmpty {
                processMemory.append(ProcessMemorySample(date: table.date, residentBytes: resident))
            }
        }
    }

    // MARK: Buckets

    public func track(_ tier: HistoryTier) -> BucketTrack {
        tracks[index(tier)]
    }

    private func index(_ tier: HistoryTier) -> Int {
        HistoryTier.allCases.firstIndex(of: tier) ?? 0
    }

    /// The buckets of `tier` over the last `seconds` before `now`.
    public func buckets(_ tier: HistoryTier, seconds: TimeInterval, now: Date) -> [HistoryBucket] {
        tracks[index(tier)].buckets(in: now.addingTimeInterval(-seconds) ... now)
    }

    /// Buckets read back from disk at launch: FleetBar's own add to what
    /// the rounds since have put in, a recorder's go to `recorded`.
    public mutating func load(_ buckets: [HistoryBucket]) {
        for bucket in buckets {
            if bucket.source == .recorder {
                recorded.merge(bucket, policy: .replace)
            } else {
                tracks[index(bucket.tier)].merge(bucket, policy: .combine)
            }
        }
    }

    /// A server recorder's finished ten-minute buckets, fetched after the
    /// fact: kept beside FleetBar's own (the charts decide which shows
    /// where). Returns the ones that are new, to be written to disk.
    public mutating func backfill(_ buckets: [HistoryBucket], now: Date = Date()) -> [HistoryBucket] {
        let taken = buckets.filter { bucket in
            guard bucket.source == .recorder, bucket.tier == .tenMinutes, recorded.bucket(at: bucket.start) != bucket else { return false }
            return recorded.merge(bucket, policy: .replace)
        }
        recorded.prune(before: now.addingTimeInterval(-HistoryTier.tenMinutes.retention))
        return taken
    }

    /// Where a server's recorder is asked to start: after its newest bucket
    /// FleetBar has, or a week back.
    public func recordedSince(now: Date) -> Date {
        recorded.closed.last?.end ?? now.addingTimeInterval(-HistoryTier.tenMinutes.retention)
    }

    /// The open buckets, as they stand: written when the app quits, so a
    /// relaunch keeps the minutes before it.
    public var openBuckets: [HistoryBucket] {
        tracks.compactMap(\.open)
    }

    /// What a long range draws: FleetBar's own buckets of its tier (a day's
    /// minutes, a week's ten minutes) and a server recorder's ten minutes
    /// over the same span, each oldest first. Empty for the ranges of
    /// rounds.
    public func longRange(_ range: HistoryRange, now: Date) -> (own: [HistoryBucket], recorded: [HistoryBucket]) {
        guard let tier = range.tier else { return ([], []) }
        let span = now.addingTimeInterval(-range.seconds) ... now
        return (tracks[index(tier)].buckets(in: span), recorded.buckets(in: span))
    }

    /// The end of the latest bucket of FleetBar's own rounds in `tier`.
    public func latestRound(_ tier: HistoryTier) -> Date? {
        tracks[index(tier)].latestRound
    }

    /// The samples of the last `range` before `now`, oldest first.
    public func samples(in range: HistoryRange, now: Date) -> [HistorySample] {
        let start = now.addingTimeInterval(-range.seconds)
        return samples.elements.filter { $0.date >= start && $0.date <= now }
    }

    public func processMemory(in range: HistoryRange, now: Date) -> [ProcessMemorySample] {
        let start = now.addingTimeInterval(-range.seconds)
        return processMemory.elements.filter { $0.date >= start && $0.date <= now }
    }
}
