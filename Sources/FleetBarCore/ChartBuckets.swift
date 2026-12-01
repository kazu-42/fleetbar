import FleetBarAgentKit
import Foundation

/// A stretch of a chart's time that has values.
public protocol TimedBucket {
    var start: Date { get }
    var end: Date { get }
    /// The longest spacing of its rounds (`HistorySeries.roundSpacing`).
    var spacing: TimeInterval? { get }
}

extension TimedBucket {
    /// Whether the stretch of `length` seconds before this bucket was
    /// watched: its rounds came that far apart.
    func covers(_ length: TimeInterval) -> Bool {
        spacing.map { $0 >= length } ?? false
    }
}

extension HistoryBucket: TimedBucket {
    public var spacing: TimeInterval? {
        self[.roundSpacing].map { Double($0.max) }
    }
}

/// One mark of a long range's chart: neighbouring buckets merged, or the
/// part of a recorder's bucket FleetBar has no rounds in.
public struct ChartBucket: TimedBucket, Sendable, Equatable {
    /// The merged buckets' rounds and values.
    public var contents: HistoryBucket
    public var start: Date
    public var end: Date
    /// The clock-aligned group it belongs to.
    var group: Int

    public var source: HistoryBucket.Source { contents.source }
    public var tier: HistoryTier { contents.tier }
    public var middle: Date { start.addingTimeInterval(end.timeIntervalSince(start) / 2) }
    public var spacing: TimeInterval? { contents.spacing }

    public subscript(series: HistorySeries) -> SeriesStat? {
        contents[series]
    }
}

/// A long range's buckets as its charts draw them. A chart some 600 points
/// wide cannot show a day's 1,440 minutes one by one, and every mark costs
/// time at each redraw (every round, every move of the pointer), so
/// neighbouring buckets are merged into groups of a few, aligned to the
/// clock so that a group does not shift as time passes. A group keeps the
/// least and the most of its buckets, so a short peak still shows in the
/// band. Nothing is merged across a gap (a missing stretch the rounds'
/// spacing does not cover), a change of source or of tier: a gap stays a
/// gap, a server recorder's stretch stays its own.
public enum ChartBuckets {
    /// The marks a chart takes at most for its range: five-minute groups
    /// over a day (288), half-hour groups over a week (336). Drawing a
    /// chart of a day's minutes one by one took 29 ms (75 ms with three
    /// series) at every redraw; in five-minute groups 8 ms (17 ms), about
    /// what a chart of the rounds takes.
    public static let limit = 340

    /// Group sizes, in buckets: a minute group divides ten minutes, so it
    /// never straddles a recorder's ten-minute bucket; a ten-minute group
    /// divides an hour.
    static func sizes(_ tier: HistoryTier) -> [Int] {
        tier == .minute ? [1, 2, 5, 10] : [1, 2, 3, 6]
    }

    /// The least group size that keeps `span` within `limit` groups.
    public static func groupSize(_ tier: HistoryTier, span: TimeInterval, limit: Int) -> Int {
        let slots = span / tier.duration
        let sizes = sizes(tier)
        return sizes.first { slots / Double($0) <= Double(limit) } ?? sizes[sizes.count - 1]
    }

    /// `buckets`, oldest first, merged for a chart of `span`.
    public static func merge(_ buckets: [HistoryBucket], span: ClosedRange<Date>, limit: Int = limit) -> [ChartBucket] {
        merge(pieces: buckets.map { ChartBucket(contents: $0, start: $0.start, end: $0.end, group: 0) }, span: span, limit: limit)
    }

    /// A long range's chart from FleetBar's own buckets and a server
    /// recorder's: each stretch drawn from whichever watched it. Over a day
    /// (minutes) a recorder's ten minutes fill only the minutes FleetBar has
    /// no answered round in, so the edges of a gap are filled too and
    /// FleetBar's minutes stay; over a week (ten minutes) a bucket FleetBar
    /// watched for less than nine of its ten minutes (a gap's edge) gives
    /// way to the recorder's when that covers more, so a minute of rounds
    /// does not stand for the whole ten.
    public static func chart(own: [HistoryBucket], recorded: [HistoryBucket], span: ClosedRange<Date>, limit: Int = limit) -> [ChartBucket] {
        var pieces = own.map { ChartBucket(contents: $0, start: $0.start, end: $0.end, group: 0) }
        for bucket in recorded {
            let inside = own.filter { $0.end > bucket.start && $0.start < bucket.end }
            if inside.first?.tier == .tenMinutes {
                // One of FleetBar's own ten minutes: the one watched longer.
                guard let mine = inside.first(where: { $0.start == bucket.start }) else {
                    pieces.append(ChartBucket(contents: bucket, start: bucket.start, end: bucket.end, group: 0))
                    continue
                }
                // FleetBar's stays unless it watched clearly less: its first
                // round after a launch has no spacing, a whole bucket of its
                // rounds may count a little under ten minutes.
                let watched = covered(mine)
                if watched < 0.9 * mine.tier.duration, covered(bucket) > watched,
                   let index = pieces.firstIndex(where: { $0.start == mine.start && $0.source == .rounds })
                {
                    pieces[index] = ChartBucket(contents: bucket, start: bucket.start, end: bucket.end, group: 0)
                }
            } else {
                // FleetBar's minutes: the recorder's average where none was answered.
                for stretch in HistoryGaps.gaps(inside, span: bucket.start ... bucket.end, minimum: HistoryTier.minute.duration, has: { $0.answered > 0 }) {
                    pieces.append(ChartBucket(contents: bucket, start: stretch.lowerBound, end: stretch.upperBound, group: 0))
                }
            }
        }
        pieces.sort { ($0.start, $0.source == .rounds ? 0 : 1) < ($1.start, $1.source == .rounds ? 0 : 1) }
        return merge(pieces: pieces, span: span, limit: limit)
    }

    /// The seconds of its ten minutes a bucket's rounds watched: the sum of
    /// their spacing (`HistorySeries.roundSpacing`), at most the bucket. A
    /// bucket written before rounds kept their spacing counts as whole.
    static func covered(_ bucket: HistoryBucket) -> TimeInterval {
        guard let spacing = bucket[.roundSpacing] else { return bucket.tier.duration }
        return min(bucket.tier.duration, Double(spacing.mean) * Double(spacing.count))
    }

    /// Pieces, oldest first, merged into clock-aligned groups: never across
    /// a gap, a source or a tier.
    static func merge(pieces: [ChartBucket], span: ClosedRange<Date>, limit: Int) -> [ChartBucket] {
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        var result: [ChartBucket] = []
        for var piece in pieces {
            let size = Double(groupSize(piece.tier, span: length, limit: limit))
            piece.group = Int((piece.start.timeIntervalSince1970 / (piece.tier.duration * size)).rounded(.down))
            if var last = result.last, last.tier == piece.tier, last.source == piece.source, last.group == piece.group,
               HistoryGaps.follows(piece, last)
            {
                // The same recorder bucket cut in two by FleetBar's minutes
                // is one reading: its parts do not add up.
                if last.contents != piece.contents { last.contents.merge(piece.contents) }
                last.end = piece.end
                result[result.count - 1] = last
            } else {
                result.append(piece)
            }
        }
        return result
    }
}

/// Where a chart of buckets has data and where it has none. A stretch
/// without buckets is a gap unless the rounds' spacing covers it: rounds a
/// few minutes apart (a long closed interval, Low Power Mode) leave minutes
/// without a bucket while FleetBar watched the host all along.
public enum HistoryGaps {
    /// `bucket` comes right after `last`, or after a stretch its rounds'
    /// spacing covers.
    static func follows(_ bucket: some TimedBucket, _ last: some TimedBucket) -> Bool {
        let hole = bucket.start.timeIntervalSince(last.end)
        return hole < 0.5 || bucket.covers(hole)
    }

    /// Runs of buckets that follow one another without a gap, each with a
    /// value: a chart's line goes through a run and never across from one
    /// run to the next.
    public static func runs<Bucket: TimedBucket>(_ buckets: [Bucket], has: (Bucket) -> Bool) -> [[Bucket]] {
        var runs: [[Bucket]] = []
        var current: [Bucket] = []
        for bucket in buckets {
            guard has(bucket) else {
                if !current.isEmpty { runs.append(current) }
                current = []
                continue
            }
            if let last = current.last, !follows(bucket, last) {
                runs.append(current)
                current = []
            }
            current.append(bucket)
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// The stretches of `span` no bucket with a value covers: before the
    /// first, between two, after the last. A stretch shorter than
    /// `minimum` (less than a bucket) is not one, nor one the next bucket's
    /// spacing covers (or, after the last, the last one's).
    public static func gaps<Bucket: TimedBucket>(_ buckets: [Bucket], span: ClosedRange<Date>, minimum: TimeInterval, has: (Bucket) -> Bool) -> [ClosedRange<Date>] {
        var gaps: [ClosedRange<Date>] = []
        var cursor = span.lowerBound
        var last: Bucket?
        for bucket in buckets where has(bucket) {
            let start = max(bucket.start, span.lowerBound)
            let stretch = start.timeIntervalSince(cursor)
            if stretch >= minimum, !bucket.covers(stretch) {
                gaps.append(cursor ... start)
            }
            cursor = max(cursor, min(bucket.end, span.upperBound))
            last = bucket
        }
        let tail = span.upperBound.timeIntervalSince(cursor)
        if tail >= minimum, !(last?.covers(tail) ?? false) {
            gaps.append(cursor ... span.upperBound)
        }
        return gaps
    }
}
