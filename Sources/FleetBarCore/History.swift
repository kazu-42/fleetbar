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

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }

    public var label: String {
        switch self {
        case .fiveMinutes: "5分"
        case .fifteenMinutes: "15分"
        case .hour: "1時間"
        }
    }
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
/// interval (more while the popover is closed).
public struct HostHistory: Sendable {
    public static let capacity = 1_200

    public private(set) var samples = RingBuffer<HistorySample>(capacity: capacity)
    public private(set) var processMemory = RingBuffer<ProcessMemorySample>(capacity: capacity)
    public private(set) var interfaceTotals: [String: InterfaceTotal] = [:]
    private var lastReading: Date?
    private var lastProcessTable: Date?

    public init() {}

    public mutating func record(_ report: RoundReport) {
        samples.append(HistorySample(report: report))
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
