import Foundation

/// How one process's resident memory moved over a range.
public struct LeakFinding: Sendable, Equatable {
    public var key: ProcessKey
    /// Resident bytes at the first and the last sample of the range.
    public var first: Double
    public var last: Double
    /// Its memory keeps rising: a leak suspect.
    public var rising: Bool

    public var change: Double { last - first }

    public init(key: ProcessKey, first: Double, last: Double, rising: Bool) {
        self.key = key
        self.first = first
        self.last = last
        self.rising = rising
    }
}

/// Finds processes whose resident memory keeps rising, the way a leak
/// looks, while tolerating noise, short spikes and restarts.
public enum LeakDetector {
    /// Fewer samples than this say nothing about a trend.
    static let minimumSamples = 6
    /// The samples must span at least this, and `minimumSpanShare` of the
    /// range.
    static let minimumSpan: TimeInterval = 120
    static let minimumSpanShare = 0.3
    /// The rise must reach this much, and `minimumGrowthShare` of where it
    /// started, so a few pages of noise are not a leak.
    static let minimumGrowth: Double = 8 * 1_048_576
    static let minimumGrowthShare = 0.05
    /// Of all pairs of samples that differ, this share must have the later
    /// one higher: a steady climb scores near 1, flat noise near 0.5, and a
    /// single spike moves it little.
    static let minimumConcordance = 0.75
    /// Long series are reduced to bucket medians first, which also smooths
    /// spikes and keeps the pairwise check cheap.
    static let maximumPoints = 60

    /// Every process in `samples`, keyed by pid and command. Only a process
    /// still listed in the latest sample can be rising: one that exited or
    /// restarted under a new pid is not leaking any more.
    public static func analyze(_ samples: [ProcessMemorySample], range: TimeInterval) -> [ProcessKey: LeakFinding] {
        guard let latest = samples.last else { return [:] }
        var series: [ProcessKey: [(time: TimeInterval, bytes: Double)]] = [:]
        for sample in samples {
            let time = sample.date.timeIntervalSinceReferenceDate
            for (key, bytes) in sample.residentBytes {
                series[key, default: []].append((time, bytes))
            }
        }
        var findings: [ProcessKey: LeakFinding] = [:]
        for (key, points) in series {
            guard let first = points.first, let last = points.last else { continue }
            let alive = latest.residentBytes[key] != nil
            findings[key] = LeakFinding(
                key: key,
                first: first.bytes,
                last: last.bytes,
                rising: alive && isRising(points, range: range)
            )
        }
        return findings
    }

    /// Whether `points` (oldest first) climb steadily: enough of them over
    /// enough time, medians of the thirds in order and a real rise between
    /// the first and the last, and most pairs ordered upward.
    static func isRising(_ points: [(time: TimeInterval, bytes: Double)], range: TimeInterval) -> Bool {
        guard points.count >= minimumSamples, let first = points.first, let last = points.last else { return false }
        guard last.time - first.time >= max(minimumSpan, range * minimumSpanShare) else { return false }
        let values = bucketMedians(points.map(\.bytes), maximum: maximumPoints)
        let third = values.count / 3
        let early = median(values[..<third])
        let middle = median(values[third ..< values.count - third])
        let late = median(values[(values.count - third)...])
        let growth = late - early
        guard growth >= max(minimumGrowth, early * minimumGrowthShare) else { return false }
        // The middle may wobble by a quarter of the rise, no more.
        let slack = growth / 4
        guard middle >= early - slack, late >= middle - slack else { return false }
        return concordance(values) >= minimumConcordance
    }

    /// The share of differing pairs (i < j) with the later value higher.
    static func concordance(_ values: [Double]) -> Double {
        var up = 0
        var down = 0
        for i in values.indices {
            for j in values.indices where j > i {
                if values[j] > values[i] { up += 1 } else if values[j] < values[i] { down += 1 }
            }
        }
        return up + down == 0 ? 0 : Double(up) / Double(up + down)
    }

    static func bucketMedians(_ values: [Double], maximum: Int) -> [Double] {
        guard values.count > maximum else { return values }
        let size = Int((Double(values.count) / Double(maximum)).rounded(.up))
        return stride(from: 0, to: values.count, by: size).map { start in
            median(values[start ..< min(start + size, values.count)])
        }
    }

    static func median(_ values: ArraySlice<Double>) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    static func median(_ values: [Double]) -> Double {
        median(values[...])
    }
}
