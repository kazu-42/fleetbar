#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// A host's history in buckets: per minute for a day, per ten minutes for a
// week. Each bucket keeps, for every series a chart draws, the mean, the
// least, the most and how many readings went in, so a chart can draw the
// mean with a band from the least to the most. FleetBar fills them from
// the rounds it runs anyway; a server's recorder writes ten-minute buckets
// in the same form, which FleetBar merges in afterwards (backfill). The
// types build for the servers' agents too.

/// The series a host's history keeps.
public enum HistorySeries: Int, CaseIterable, Sendable {
    case cpu, cpuUser, cpuSystem, cpuIOWait, cpuNice
    case load1, load5, load15
    case memoryUsed, memoryTotal, swapUsed
    case receive, transmit
    case gpu, gpuMemory
    case diskRead, diskWrite
    /// Seconds an answered round took.
    case roundTrip
    /// Seconds since the host's previous round in the same run of FleetBar
    /// (at most `HistorySeries.longestSpacing`), or between a recorder's
    /// readings. A stretch without buckets that the next round's spacing
    /// covers was watched, only read less often than once a bucket (a
    /// longer closed interval, Low Power Mode); a longer one (asleep, quit,
    /// relaunched) is a gap.
    case roundSpacing
    /// This Mac's way out in a round (`LocalLink`): 1 up, 0 down. A
    /// bucket whose least is 0 had a round without a way out; servers have
    /// none.
    case link

    /// Its name in the history files.
    public var code: String {
        switch self {
        case .cpu: "cpu"
        case .cpuUser: "us"
        case .cpuSystem: "sy"
        case .cpuIOWait: "io"
        case .cpuNice: "ni"
        case .load1: "l1"
        case .load5: "l5"
        case .load15: "l15"
        case .memoryUsed: "mu"
        case .memoryTotal: "mt"
        case .swapUsed: "su"
        case .receive: "rx"
        case .transmit: "tx"
        case .gpu: "g"
        case .gpuMemory: "gm"
        case .diskRead: "dr"
        case .diskWrite: "dw"
        case .roundTrip: "rt"
        case .roundSpacing: "iv"
        case .link: "ln"
        }
    }

    /// The longest spacing that still means the host was watched: the
    /// longest closed interval (300 s) doubled by Low Power Mode, with the
    /// timer's leeway.
    public static let longestSpacing: Double = 900

    static let byCode = Dictionary(uniqueKeysWithValues: allCases.map { ($0.code, $0) })
}

/// One series over a bucket: the mean, least and most of its readings, and
/// how many there were. Single precision is plenty for a chart and halves
/// a week of buckets in memory.
public struct SeriesStat: Sendable, Equatable {
    public private(set) var mean: Float
    public private(set) var min: Float
    public private(set) var max: Float
    public private(set) var count: UInt32

    public static let empty = SeriesStat(mean: 0, min: 0, max: 0, count: 0)

    public init(mean: Float, min: Float, max: Float, count: UInt32) {
        self.mean = mean
        self.min = min
        self.max = max
        self.count = count
    }

    /// One reading.
    public init(_ value: Double) {
        let value = Float(value)
        self.init(mean: value, min: value, max: value, count: 1)
    }

    public var isEmpty: Bool { count == 0 }

    public mutating func add(_ value: Double) {
        guard value.isFinite else { return }
        merge(SeriesStat(value))
    }

    /// Both stats' readings as one: the mean weighted by the counts.
    public mutating func merge(_ other: SeriesStat) {
        guard !other.isEmpty else { return }
        guard !isEmpty else {
            self = other
            return
        }
        let total = Double(count) + Double(other.count)
        mean = Float((Double(mean) * Double(count) + Double(other.mean) * Double(other.count)) / total)
        min = Swift.min(min, other.min)
        max = Swift.max(max, other.max)
        count = UInt32(Swift.min(total, Double(UInt32.max)))
    }
}

/// How finely a tier of the history cuts time, and how long it keeps it.
public enum HistoryTier: Int, CaseIterable, Sendable {
    case minute = 60
    case tenMinutes = 600

    public var duration: TimeInterval { TimeInterval(rawValue) }

    /// FleetBar keeps a day of minutes and a week of ten minutes.
    public var retention: TimeInterval {
        switch self {
        case .minute: 86_400
        case .tenMinutes: 7 * 86_400
        }
    }

    /// Its name in the history files.
    public var code: String {
        switch self {
        case .minute: "1m"
        case .tenMinutes: "10m"
        }
    }

    /// The start of the bucket `date` falls in: a whole minute, or a whole
    /// ten minutes since the epoch (and so of every hour).
    public func start(of date: Date) -> Date {
        let seconds = (date.timeIntervalSince1970 / duration).rounded(.down) * duration
        return Date(timeIntervalSince1970: seconds)
    }
}

/// One bucket of a host's history.
public struct HistoryBucket: Sendable, Equatable {
    /// Who filled it.
    public enum Source: String, Sendable {
        /// FleetBar's own rounds.
        case rounds = "f"
        /// The server's recorder, while FleetBar was not reading the host.
        case recorder = "r"
    }

    public var start: Date
    public var tier: HistoryTier
    public var source: Source
    /// Rounds that went in, and the ones the host answered.
    public var rounds: UInt32
    public var answered: UInt32
    /// By `HistorySeries.rawValue`; an empty stat for a series no reading had.
    public var stats: [SeriesStat]
    /// Temperatures by "chip/label".
    public var sensors: [String: SeriesStat]

    public init(start: Date, tier: HistoryTier, source: Source = .rounds, rounds: UInt32 = 0, answered: UInt32 = 0) {
        self.start = tier.start(of: start)
        self.tier = tier
        self.source = source
        self.rounds = rounds
        self.answered = answered
        stats = Array(repeating: .empty, count: HistorySeries.allCases.count)
        sensors = [:]
    }

    public var end: Date { start.addingTimeInterval(tier.duration) }

    public subscript(series: HistorySeries) -> SeriesStat? {
        get {
            let stat = stats[series.rawValue]
            return stat.isEmpty ? nil : stat
        }
        set {
            stats[series.rawValue] = newValue ?? .empty
        }
    }

    /// Some series has a value.
    public var hasValues: Bool {
        stats.contains { !$0.isEmpty } || !sensors.isEmpty
    }

    /// One round: whether the host answered, and its readings.
    public mutating func add(answered: Bool, values: [(HistorySeries, Double)], sensors: [String: Double] = [:]) {
        rounds += 1
        if answered { self.answered += 1 }
        for (series, value) in values {
            stats[series.rawValue].add(value)
        }
        for (name, value) in sensors {
            self.sensors[name, default: .empty].add(value)
        }
    }

    /// Both buckets' rounds as one.
    public mutating func merge(_ other: HistoryBucket) {
        rounds += other.rounds
        answered += other.answered
        for index in stats.indices where index < other.stats.count {
            stats[index].merge(other.stats[index])
        }
        for (name, stat) in other.sensors {
            sensors[name, default: .empty].merge(stat)
        }
    }

    // MARK: The line in a history file

    /// One line, without its newline:
    ///
    ///     <start>\t<source>\t<rounds>\t<answered>\t<code>=<mean>,<min>,<max>,<count>\t…
    ///
    /// `start` in seconds since 1970; sensors' codes are "t:" and the
    /// sensor's name. Several lines may hold the same bucket: a reader adds
    /// them up (a round after a restart, a backfill).
    public var line: String {
        var fields = [String(Int64(start.timeIntervalSince1970)), source.rawValue, String(rounds), String(answered)]
        for series in HistorySeries.allCases {
            let stat = stats[series.rawValue]
            guard !stat.isEmpty else { continue }
            fields.append(series.code + "=" + Self.text(stat))
        }
        for name in sensors.keys.sorted() {
            guard let stat = sensors[name], !stat.isEmpty else { continue }
            fields.append("t:" + Self.clean(name) + "=" + Self.text(stat))
        }
        return fields.joined(separator: "\t")
    }

    /// A line of a history file of `tier`; nil for one that is not one (a
    /// line cut short by a crash, say).
    public init?(line: some StringProtocol, tier: HistoryTier) {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count >= 4, let seconds = Int64(fields[0]), seconds >= 0, seconds % Int64(tier.rawValue) == 0,
              let source = Source(rawValue: String(fields[1])), let rounds = UInt32(fields[2]), let answered = UInt32(fields[3]), answered <= rounds
        else {
            return nil
        }
        self.init(start: Date(timeIntervalSince1970: TimeInterval(seconds)), tier: tier, source: source, rounds: rounds, answered: answered)
        for field in fields.dropFirst(4) {
            guard let equals = field.firstIndex(of: "=") else { return nil }
            let code = field[..<equals]
            guard let stat = Self.stat(field[field.index(after: equals)...]) else { return nil }
            if code.hasPrefix("t:") {
                sensors[String(code.dropFirst(2))] = stat
            } else if let series = HistorySeries.byCode[String(code)] {
                stats[series.rawValue] = stat
            }
            // A code this build does not know is skipped: a newer one wrote it.
        }
    }

    static func text(_ stat: SeriesStat) -> String {
        "\(number(stat.mean)),\(number(stat.min)),\(number(stat.max)),\(stat.count)"
    }

    /// Five significant digits at most, as short as they go: "12.34",
    /// "0.5", "2.0123e10".
    static func number(_ value: Float) -> String {
        guard value.isFinite else { return "0" }
        if value == value.rounded(), abs(value) < 1e6 { return String(Int(value)) }
        let magnitude = Double(abs(value))
        let exponent = decimalExponent(magnitude)
        if exponent >= -3, exponent < 6 {
            return FleetText.fixed(Double(value), max(0, 4 - exponent)).trimmingZeros
        }
        // Large byte counts: mantissa and exponent.
        var mantissa = Double(value)
        for _ in 0 ..< abs(exponent) { mantissa = exponent > 0 ? mantissa / 10 : mantissa * 10 }
        return FleetText.fixed(mantissa, 4).trimmingZeros + "e" + String(exponent)
    }

    /// The power of ten of `value`'s leading digit: 12.3 → 1, 0.05 → -2.
    static func decimalExponent(_ value: Double) -> Int {
        guard value > 0, value.isFinite else { return 0 }
        var exponent = 0
        var scaled = value
        while scaled >= 10 { scaled /= 10; exponent += 1 }
        while scaled < 1 { scaled *= 10; exponent -= 1 }
        return exponent
    }

    static func stat(_ text: some StringProtocol) -> SeriesStat? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 4, let mean = Float(parts[0]), let min = Float(parts[1]), let max = Float(parts[2]), let count = UInt32(parts[3]),
              mean.isFinite, min.isFinite, max.isFinite, count > 0, min <= max
        else {
            return nil
        }
        return SeriesStat(mean: mean, min: min, max: max, count: count)
    }

    /// A sensor's name as a code: no tab, newline, "=" or ",".
    static func clean(_ name: String) -> String {
        String(name.map { "\t\n\r=,".contains($0) ? "_" : $0 })
    }
}

private extension String {
    /// "12.3400" → "12.34", "5.0000" → "5".
    var trimmingZeros: String {
        guard contains(".") else { return self }
        var text = self
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

/// One tier of a host's history: its closed buckets, oldest first and no
/// older than the tier keeps, and the bucket the rounds are going into.
public struct BucketTrack: Sendable {
    public let tier: HistoryTier
    public private(set) var closed: [HistoryBucket] = []
    public private(set) var open: HistoryBucket?

    public init(tier: HistoryTier) {
        self.tier = tier
    }

    /// One round at `date`. The open bucket closes on the first round after
    /// its end, and is returned to be kept. A round older than the open
    /// bucket (the clock went back) is merged into its own bucket and
    /// returned as the part to keep.
    public mutating func add(date: Date, answered: Bool, values: [(HistorySeries, Double)], sensors: [String: Double] = [:]) -> [HistoryBucket] {
        let start = tier.start(of: date)
        if var open, start == open.start {
            open.add(answered: answered, values: values, sensors: sensors)
            self.open = open
            return []
        }
        var round = HistoryBucket(start: start, tier: tier)
        round.add(answered: answered, values: values, sensors: sensors)
        if let open, start < open.start {
            merge(round, policy: .combine)
            return [round]
        }
        var kept: [HistoryBucket] = []
        if let open {
            insert(open, policy: .combine)
            kept.append(open)
        }
        open = round
        prune(before: date.addingTimeInterval(-tier.retention))
        return kept
    }

    /// How a bucket from elsewhere goes in.
    public enum MergePolicy: Sendable {
        /// Its rounds add to those of the same bucket (a restart, a load).
        case combine
        /// It takes the place of the bucket of the same stretch: a server
        /// recorder's finished bucket, told again.
        case replace
    }

    /// Merges `bucket` in; false when the policy left it out. It never
    /// goes into the open bucket, whose rounds alone are written when it
    /// closes: a bucket read back for the same stretch (the app restarted
    /// within it) waits among the closed ones and the two add up there.
    @discardableResult
    public mutating func merge(_ bucket: HistoryBucket, policy: MergePolicy) -> Bool {
        guard bucket.tier == tier else { return false }
        return insert(bucket, policy: policy)
    }

    /// The closed bucket that starts at `start`.
    public func bucket(at start: Date) -> HistoryBucket? {
        let index = closed.partitionPoint { $0.start >= start }
        return index < closed.count && closed[index].start == start ? closed[index] : nil
    }

    @discardableResult
    private mutating func insert(_ bucket: HistoryBucket, policy: MergePolicy) -> Bool {
        // Binary search for its place: buckets arrive mostly at the end.
        var low = 0
        var high = closed.count
        while low < high {
            let middle = (low + high) / 2
            if closed[middle].start < bucket.start { low = middle + 1 } else { high = middle }
        }
        if low < closed.count, closed[low].start == bucket.start {
            switch policy {
            case .combine: closed[low].merge(bucket)
            case .replace: closed[low] = bucket
            }
            return true
        }
        closed.insert(bucket, at: low)
        return true
    }

    /// Drops closed buckets that ended before `date`.
    public mutating func prune(before date: Date) {
        let keep = closed.firstIndex { $0.end > date } ?? closed.count
        if keep > 0 { closed.removeFirst(keep) }
    }

    /// The buckets that overlap `span`, the open one included (added to a
    /// closed one of the same stretch), oldest first.
    public func buckets(in span: ClosedRange<Date>) -> [HistoryBucket] {
        var result = closed.filter { $0.end > span.lowerBound && $0.start <= span.upperBound }
        if let open, open.end > span.lowerBound, open.start <= span.upperBound {
            if let last = result.last, last.start == open.start {
                result[result.count - 1].merge(open)
            } else {
                result.append(open)
            }
        }
        return result
    }

    /// The end of the latest bucket FleetBar's own rounds filled.
    public var latestRound: Date? {
        if let open, open.source == .rounds { return open.end }
        return closed.last { $0.source == .rounds }?.end
    }
}

extension Array {
    /// The first index whose element `belongs` to the second part, in an
    /// array split in two by it (binary search).
    func partitionPoint(_ belongs: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if belongs(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
