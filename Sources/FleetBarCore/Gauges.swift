import Foundation

/// One arc of a ring gauge, in turns clockwise from the top: 0 is twelve
/// o'clock and 1 a full turn.
public struct RingArc: Equatable, Sendable {
    public var start: Double
    public var end: Double
    /// The index of the part it draws; nil for the remainder.
    public var part: Int?

    public init(start: Double, end: Double, part: Int?) {
        self.start = start
        self.end = end
        self.part = part
    }
}

/// The ring gauge of Stats' popups: the parts one after another clockwise
/// from the top, then the remainder (idle, free) in grey.
public enum RingGeometry {
    /// `parts` are fractions of the whole. A part that is not a finite
    /// positive number draws nothing, and parts past a full turn are cut
    /// there, so the ring never overruns itself.
    public static func arcs(_ parts: [Double]) -> [RingArc] {
        var arcs: [RingArc] = []
        var position = 0.0
        for (index, value) in parts.enumerated() {
            let end = min(1, position + sanitized(value))
            if end > position {
                arcs.append(RingArc(start: position, end: end, part: index))
            }
            position = end
        }
        if position < 1 {
            arcs.append(RingArc(start: position, end: 1, part: nil))
        }
        return arcs
    }

    /// What the ring's centre reads: the parts together, at most a whole.
    public static func total(_ parts: [Double]) -> Double {
        min(1, parts.reduce(0) { $0 + sanitized($1) })
    }

    private static func sanitized(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}

/// The half-circle gauge of Stats' memory pressure: segments over the top
/// of a half circle from its left end (0) to its right end (1), a small
/// gap between them, and a needle in the middle of the active one.
public enum HalfGaugeGeometry {
    /// The gap between two segments, in half turns, as Stats draws it.
    public static let gap = 0.025

    /// The span of each segment; `weights` are relative sizes.
    public static func spans(_ weights: [Double]) -> [ClosedRange<Double>] {
        let clean = weights.map { $0.isFinite ? max(0, $0) : 0 }
        let total = clean.reduce(0, +)
        guard total > 0 else { return [] }
        let drawn = 1 - gap * Double(clean.count - 1)
        var position = 0.0
        return clean.map { weight in
            let end = position + weight / total * drawn
            defer { position = end + gap }
            return position ... end
        }
    }

    /// Where the needle points, between 0 and 1; nil for no active segment.
    public static func needle(_ weights: [Double], active: Int?) -> Double? {
        let spans = spans(weights)
        guard let active, spans.indices.contains(active) else { return nil }
        return (spans[active].lowerBound + spans[active].upperBound) / 2
    }
}

/// The two halves of a mirrored chart (Stats' network chart): upload
/// above the middle line and download below it, or write above and read
/// below, each to its own maximum. Each half keeps a round bound with its
/// label, so its range is never a guess.
public struct MirroredScale: Equatable, Sendable {
    public var upper: ChartScale
    public var lower: ChartScale

    public init(upper: [Double], lower: [Double]) {
        self.upper = .rate(maximum: Self.maximum(upper))
        self.lower = .rate(maximum: Self.maximum(lower))
    }

    /// How far a value of the upper half reaches from the middle line, as
    /// a fraction of the half's height.
    public func upperFraction(_ value: Double) -> Double {
        Self.fraction(value, of: upper.upperBound)
    }

    public func lowerFraction(_ value: Double) -> Double {
        Self.fraction(value, of: lower.upperBound)
    }

    static func fraction(_ value: Double, of bound: Double) -> Double {
        guard bound > 0, value.isFinite else { return 0 }
        return min(1, max(0, value / bound))
    }

    private static func maximum(_ values: [Double]) -> Double {
        values.filter(\.isFinite).max() ?? 0
    }
}

/// A cell of Stats' connectivity grid.
public enum ConnectivityCell: Equatable, Sendable {
    case answered
    case failed
    /// No round fell in it (yet).
    case none
}

public enum ConnectivityGrid {
    /// The last `count` rounds, oldest first, one cell each. Before enough
    /// rounds have run the grid starts with empty cells, so the newest
    /// round is always the last cell.
    public static func cells(_ answered: [Bool], count: Int) -> [ConnectivityCell] {
        guard count > 0 else { return [] }
        let recent = answered.suffix(count).map { $0 ? ConnectivityCell.answered : .failed }
        return Array(repeating: .none, count: count - recent.count) + recent
    }

    /// This Mac's last `count` rounds, oldest first: up, down, or no data
    /// (no path yet, no server round to tell).
    public static func cells(links: [Bool?], count: Int) -> [ConnectivityCell] {
        guard count > 0 else { return [] }
        let recent = links.suffix(count).map { link -> ConnectivityCell in
            link.map { $0 ? .answered : .failed } ?? .none
        }
        return Array(repeating: .none, count: count - recent.count) + recent
    }

    /// The same from a long range's history buckets: a cell with a bucket
    /// that has a round the host did not answer is failed, one whose
    /// buckets' rounds were all answered answered, one without empty.
    /// `local`: This Mac's, whose cells follow its way out (`link`): failed
    /// with a round without one, answered when every round had it, empty
    /// without a verdict (asleep, FleetBar not running, history from
    /// before).
    public static func cells(_ buckets: [HistoryBucket], span: ClosedRange<Date>, count: Int, local: Bool = false) -> [ConnectivityCell] {
        guard count > 0 else { return [] }
        var cells = Array(repeating: ConnectivityCell.none, count: count)
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        guard length > 0 else { return cells }
        for bucket in buckets where bucket.rounds > 0 && bucket.end > span.lowerBound && bucket.start <= span.upperBound {
            let failed: Bool
            if local {
                guard let link = bucket[.link] else { continue }
                failed = link.min < 1
            } else {
                failed = bucket.answered < bucket.rounds
            }
            let first = max(0, Int(bucket.start.timeIntervalSince(span.lowerBound) / length * Double(count)))
            let last = min(count - 1, Int((bucket.end.timeIntervalSince(span.lowerBound) - 0.001) / length * Double(count)))
            guard first <= last else { continue }
            for index in first ... last {
                if failed {
                    cells[index] = .failed
                } else if cells[index] == .none {
                    cells[index] = .answered
                }
            }
        }
        return cells
    }

    /// `span` cut into `count` equal buckets, oldest first. A bucket with a
    /// failed round is failed, one with only answered rounds answered, and
    /// one without rounds empty; rounds outside `span` are left out.
    /// `local`: This Mac's, by its way out in each round (`link`); a round
    /// without a verdict counts as none.
    public static func buckets(_ samples: [HistorySample], span: ClosedRange<Date>, count: Int, local: Bool = false) -> [ConnectivityCell] {
        guard count > 0 else { return [] }
        var cells = Array(repeating: ConnectivityCell.none, count: count)
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        guard length > 0 else { return cells }
        for sample in samples where span.contains(sample.date) {
            let up: Bool
            if local {
                guard let link = sample.link else { continue }
                up = link
            } else {
                up = sample.answered
            }
            let position = sample.date.timeIntervalSince(span.lowerBound) / length
            let index = min(count - 1, Int(position * Double(count)))
            if !up {
                cells[index] = .failed
            } else if cells[index] == .none {
                cells[index] = .answered
            }
        }
        return cells
    }
}
