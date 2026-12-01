import Charts
import FleetBarCore
import SwiftUI

// Charts of a host's history buckets over the long ranges (24 hours, 7
// days): each series' mean as a line with a faint band from its least to
// its most, broken wherever a bucket is missing, and the stretches without
// any data shaded and labelled データなし, never bridged and never drawn as
// zero. A server recorder's ten-minute buckets in the 24-hour chart are
// drawn as dashed steps, so they never pass for minutes.

/// What the panes draw over a long range instead of the rounds.
struct LongRangeHistory {
    var range: HistoryRange
    /// FleetBar's own buckets of the range: what the connection history
    /// counts.
    var rounds: [HistoryBucket]
    /// A server recorder's buckets of the range.
    var recorded: [HistoryBucket]
    /// Both, merged for the charts (`ChartBuckets.chart`).
    var chart: [ChartBucket]

    init?(_ history: HostHistory, range: HistoryRange, now: Date) {
        guard range.tier != nil else { return nil }
        let (own, recorded) = history.longRange(range, now: now)
        self.init(range: range, own: own, recorded: recorded, now: now)
    }

    init(range: HistoryRange, own: [HistoryBucket], recorded: [HistoryBucket] = [], now: Date) {
        self.range = range
        rounds = own
        self.recorded = recorded
        chart = ChartBuckets.chart(own: own, recorded: recorded, span: now.addingTimeInterval(-range.seconds) ... now)
    }

    /// Every bucket of the range, FleetBar's and a recorder's: for the
    /// charts' scales.
    var buckets: [HistoryBucket] {
        rounds + recorded
    }

    /// How the charts draw the buckets, for the sections' notes.
    var legend: String {
        let tier = range.tier ?? .minute
        let minutes = Int(tier.duration) / 60 * ChartBuckets.groupSize(tier, span: range.seconds, limit: ChartBuckets.limit)
        var text = "線は\(minutes)分ごとの平均、帯はその間の最小〜最大。灰色はデータのない時間です"
        if chart.contains(where: { $0.source == .recorder }) {
            text += "。破線はサーバーが記録した10分ごとの平均です"
        }
        return text
    }

    /// The note that replaces the sections built from the rounds' process
    /// lists, which only the shorter ranges keep.
    static let processNote = "24時間と7日の期間ではプロセスを記録しないため、1時間以下の期間で表示します。"
}

/// One series of a chart of buckets.
struct BucketSeries {
    var name: String
    var color: Color
    var series: HistorySeries
    /// Applied to the stored value for display (seconds to milliseconds).
    var scale: Double = 1
}

/// The shading of a stretch without data, labelled データなし across it
/// where it is wide enough, upright where it is only a strip.
private struct GapMark: ChartContent {
    let gap: ClosedRange<Date>
    let span: ClosedRange<Date>
    let yRange: ClosedRange<Double>

    var body: some ChartContent {
        let share = gap.upperBound.timeIntervalSince(gap.lowerBound) / span.upperBound.timeIntervalSince(span.lowerBound)
        RectangleMark(
            xStart: .value("時刻", gap.lowerBound),
            xEnd: .value("時刻", gap.upperBound),
            yStart: .value("値", yRange.lowerBound),
            yEnd: .value("値", yRange.upperBound)
        )
        .foregroundStyle(Color.secondary.opacity(0.09))
        .annotation(position: .overlay, alignment: .center) {
            if share >= 0.07 {
                label
            } else if share >= 0.025 {
                label
                    .fixedSize()
                    .rotationEffect(.degrees(-90))
            }
        }
    }

    private var label: some View {
        Text("データなし")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
    }
}

/// A point of a chart of buckets: one mark of one series.
private struct BucketPoint: Identifiable {
    var id: Int
    /// The series and its part: a line runs only within one.
    var group: String
    var color: Color
    var date: Date
    var mean: Double
    var low: Double
    var high: Double
    /// Drawn as a server recorder's: dashed steps.
    var recorder: Bool
    /// The only mark of its part: a dot, since a line needs two.
    var alone: Bool
}

/// The parts of the line of a series: the runs of marks with a value, cut
/// where the source changes, so a recorder's stretch has its own style. A
/// part after such a change starts at the mark before it, so the line
/// stays unbroken where no bucket is missing.
private func parts(_ buckets: [ChartBucket], has: (ChartBucket) -> Bool) -> [(marks: [ChartBucket], recorder: Bool)] {
    var parts: [(marks: [ChartBucket], recorder: Bool)] = []
    for run in HistoryGaps.runs(buckets, has: has) {
        var current: [ChartBucket] = []
        for bucket in run {
            if let last = current.last, last.source != bucket.source {
                parts.append((current, last.source == .recorder))
                current = [last]
            }
            current.append(bucket)
        }
        if let last = current.last {
            parts.append((current, last.source == .recorder))
        }
    }
    return parts
}

/// The points of `series` over `buckets`, each value placed by `position`.
private func points(
    _ buckets: [ChartBucket],
    series: [(key: String, color: Color, series: HistorySeries)],
    position: (Int, Float) -> Double
) -> [BucketPoint] {
    var points: [BucketPoint] = []
    for (index, item) in series.enumerated() {
        for (number, part) in parts(buckets, has: { $0[item.series] != nil }).enumerated() {
            for bucket in part.marks {
                guard let stat = bucket[item.series] else { continue }
                points.append(BucketPoint(
                    id: points.count,
                    group: "\(item.key)-\(number)",
                    color: item.color,
                    date: bucket.middle,
                    mean: position(index, stat.mean),
                    low: position(index, stat.min),
                    high: position(index, stat.max),
                    recorder: part.recorder,
                    alone: part.marks.count == 1
                ))
            }
        }
    }
    return points
}

/// The stretches without data: shorter than the shortest mark is no gap.
private func gaps(_ buckets: [ChartBucket], span: ClosedRange<Date>, has: (ChartBucket) -> Bool) -> [ClosedRange<Date>] {
    let shortest = buckets.map(\.tier.duration).min() ?? HistoryTier.minute.duration
    return HistoryGaps.gaps(buckets, span: span, minimum: shortest, has: has)
}

/// The mark nearest the pointer, or the gap it is in.
private func selected(_ selection: Date?, buckets: [ChartBucket], gaps: [ClosedRange<Date>], has: (ChartBucket) -> Bool) -> (bucket: ChartBucket?, gap: ClosedRange<Date>?)? {
    guard let selection else { return nil }
    if let gap = gaps.first(where: { $0.contains(selection) }) {
        return (nil, gap)
    }
    let nearest = buckets.filter(has).min {
        abs($0.middle.timeIntervalSince(selection)) < abs($1.middle.timeIntervalSince(selection))
    }
    return nearest.map { ($0, nil) }
}

private func axisMarks(_ span: ClosedRange<Date>) -> some AxisContent {
    AxisMarks(values: HistoryAxis.ticks(span)) { value in
        AxisGridLine()
        AxisTick()
        AxisValueLabel {
            if let date = value.as(Date.self) {
                Text(HistoryAxis.label(date, span: span))
            }
        }
    }
}

/// The read-out's title: the mark's stretch, and where it comes from.
private func title(_ bucket: ChartBucket, span: ClosedRange<Date>) -> String {
    HistoryAxis.stretch(bucket.start, bucket.end, span: span) + (bucket.source == .recorder ? "  サーバーの記録（10分の平均）" : "")
}

private func gapTitle(_ gap: ClosedRange<Date>, span: ClosedRange<Date>) -> String {
    HistoryAxis.stretch(gap.lowerBound, gap.upperBound, span: span)
}

/// A chart of buckets over a long range, in the style of `HistoryChart`.
struct BucketChart: View {
    var buckets: [ChartBucket]
    var span: ClosedRange<Date>
    var series: [BucketSeries]
    var yDomain: ClosedRange<Double>
    var yTicks: [Double]
    var axisLabel: (Double) -> String
    var valueLabel: (Double) -> String
    var reference: (value: Double, label: String)?
    /// More lines for the read-out, such as the parts of the total.
    var details: ((ChartBucket) -> [(color: Color, text: String)])?
    var height: CGFloat = 170

    @State private var selection: Date?

    private func has(_ bucket: ChartBucket) -> Bool {
        series.contains { bucket[$0.series] != nil }
    }

    private var maximumLabel: String? {
        let values = buckets.flatMap { bucket in series.compactMap { item in bucket[item.series].map { Double($0.max) * item.scale } } }
        return values.max().map { "最大 \(valueLabel($0))" }
    }

    var body: some View {
        let gaps = gaps(buckets, span: span, has: has)
        let points = points(buckets, series: series.map { ($0.name, $0.color, $0.series) }) { index, value in
            Double(value) * series[index].scale
        }
        VStack(alignment: .leading, spacing: 4) {
            if series.count > 1 {
                ChartLegend(items: series.map { ($0.color, $0.name) })
            }
            chart(points: points, gaps: gaps)
        }
    }

    private func chart(points: [BucketPoint], gaps: [ClosedRange<Date>]) -> some View {
        Chart {
            ForEach(Array(gaps.enumerated()), id: \.offset) { _, gap in
                GapMark(gap: gap, span: span, yRange: yDomain)
            }
            ForEach(points) { point in
                AreaMark(
                    x: .value("時刻", point.date),
                    yStart: .value("最小", point.low),
                    yEnd: .value("最大", point.high),
                    series: .value("帯", point.group)
                )
                .foregroundStyle(point.color.opacity(0.16))
                .interpolationMethod(point.recorder ? .stepCenter : .linear)
                LineMark(
                    x: .value("時刻", point.date),
                    y: .value("平均", point.mean),
                    series: .value("系列", point.group)
                )
                .foregroundStyle(point.color)
                .lineStyle(StrokeStyle(lineWidth: point.recorder ? 1.4 : 1.2, dash: point.recorder ? [4, 3] : []))
                .interpolationMethod(point.recorder ? .stepCenter : .linear)
                if point.alone {
                    PointMark(x: .value("時刻", point.date), y: .value("平均", point.mean))
                        .foregroundStyle(point.color)
                        .symbolSize(12)
                }
            }
            if let reference {
                RuleMark(y: .value("基準", reference.value))
                    .foregroundStyle(Color.gray)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: reference.value >= yDomain.upperBound * 0.9 ? .bottom : .top, alignment: .trailing) {
                        Text(reference.label)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
            }
            if let selection, let selected = selected(selection, buckets: buckets, gaps: gaps, has: has) {
                RuleMark(x: .value("時刻", selected.bucket?.middle ?? selection))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        if let bucket = selected.bucket {
                            ChartReadout(title: title(bucket, span: span), rows: readout(bucket))
                        } else if let gap = selected.gap {
                            ChartReadout(title: gapTitle(gap, span: span), rows: [(Color.secondary, "データなし")])
                        }
                    }
            }
        }
        .chartXScale(domain: span)
        .chartYScale(domain: yDomain)
        .chartXAxis { axisMarks(span) }
        .chartYAxis {
            AxisMarks(position: .leading, values: yTicks) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(axisLabel(number))
                    }
                }
            }
        }
        .chartPlotStyle { plot in
            plot
                .background(StatsPalette.chartBox, in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if let maximumLabel {
                        Text(maximumLabel)
                            .font(.system(size: 9, weight: .light))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .padding(4)
                    }
                }
        }
        .chartXSelection(value: $selection)
        .frame(height: height)
    }

    private func readout(_ bucket: ChartBucket) -> [(color: Color, text: String)] {
        var rows: [(color: Color, text: String)] = series.compactMap { item in
            bucket[item.series].map { stat in
                (item.color, "\(item.name)  平均 \(valueLabel(Double(stat.mean) * item.scale))（\(valueLabel(Double(stat.min) * item.scale))〜\(valueLabel(Double(stat.max) * item.scale))）")
            }
        }
        if let details {
            rows += details(bucket)
        }
        return rows
    }
}

/// Upload above the middle and download below it, as `MirroredRateChart`,
/// over a long range's buckets: each half's mean with its band, each to
/// its own bound.
struct BucketMirroredChart: View {
    var buckets: [ChartBucket]
    var span: ClosedRange<Date>
    var upper: (name: String, color: Color, series: HistorySeries)
    var lower: (name: String, color: Color, series: HistorySeries)
    var height: CGFloat = 190

    @State private var selection: Date?

    private func has(_ bucket: ChartBucket) -> Bool {
        bucket[upper.series] != nil || bucket[lower.series] != nil
    }

    var body: some View {
        // Each half to its band's top, so no band is cut off.
        let scale = MirroredScale(
            upper: buckets.compactMap { $0[upper.series].map { Double($0.max) } },
            lower: buckets.compactMap { $0[lower.series].map { Double($0.max) } }
        )
        let gaps = gaps(buckets, span: span, has: has)
        let points = points(buckets, series: [("u", upper.color, upper.series), ("l", lower.color, lower.series)]) { index, value in
            index == 0 ? scale.upperFraction(Double(value)) : -scale.lowerFraction(Double(value))
        }
        VStack(alignment: .leading, spacing: 4) {
            ChartLegend(items: [(upper.color, upper.name), (lower.color, lower.name)])
            chart(scale, points: points, gaps: gaps)
        }
    }

    private func chart(_ scale: MirroredScale, points: [BucketPoint], gaps: [ClosedRange<Date>]) -> some View {
        Chart {
            ForEach(Array(gaps.enumerated()), id: \.offset) { _, gap in
                GapMark(gap: gap, span: span, yRange: -1 ... 1)
            }
            ForEach(points) { point in
                AreaMark(
                    x: .value("時刻", point.date),
                    yStart: .value("最小", point.low),
                    yEnd: .value("最大", point.high),
                    series: .value("帯", point.group)
                )
                .foregroundStyle(point.color.opacity(0.2))
                .interpolationMethod(point.recorder ? .stepCenter : .linear)
                LineMark(
                    x: .value("時刻", point.date),
                    y: .value("平均", point.mean),
                    series: .value("系列", point.group)
                )
                .foregroundStyle(point.color)
                .lineStyle(StrokeStyle(lineWidth: 1.2, dash: point.recorder ? [4, 3] : []))
                .interpolationMethod(point.recorder ? .stepCenter : .linear)
                if point.alone {
                    PointMark(x: .value("時刻", point.date), y: .value("平均", point.mean))
                        .foregroundStyle(point.color)
                        .symbolSize(12)
                }
            }
            RuleMark(y: .value("中央", 0))
                .foregroundStyle(Color.secondary.opacity(0.3))
                .lineStyle(StrokeStyle(lineWidth: 0.5))
            if let selection, let selected = selected(selection, buckets: buckets, gaps: gaps, has: has) {
                RuleMark(x: .value("時刻", selected.bucket?.middle ?? selection))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        if let bucket = selected.bucket {
                            ChartReadout(title: title(bucket, span: span), rows: [upper, lower].map { item in
                                (item.color, "\(item.name)  " + (bucket[item.series].map { "平均 \(rate($0.mean))（\(rate($0.min))〜\(rate($0.max))）" } ?? "—"))
                            })
                        } else if let gap = selected.gap {
                            ChartReadout(title: gapTitle(gap, span: span), rows: [(Color.secondary, "データなし")])
                        }
                    }
            }
        }
        .chartXScale(domain: span)
        .chartYScale(domain: -1 ... 1)
        .chartXAxis { axisMarks(span) }
        .chartYAxis {
            AxisMarks(position: .leading, values: [-1, -0.5, 0, 0.5, 1]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let position = value.as(Double.self) {
                        Text(position >= 0 ? scale.upper.label(position * scale.upper.upperBound) : scale.lower.label(-position * scale.lower.upperBound))
                    }
                }
            }
        }
        .chartPlotStyle { plot in
            plot.background(StatsPalette.chartBox, in: RoundedRectangle(cornerRadius: 6))
        }
        .chartXSelection(value: $selection)
        .frame(height: height)
    }

    private func rate(_ value: Float) -> String {
        Format.rate(Int(Double(value).rounded()))
    }
}

/// What a long range shows instead of sections that need the rounds'
/// process lists.
struct LongRangeNote: View {
    let title: String
    let text: String

    var body: some View {
        PaneSection(title: title) {
            Label(text, systemImage: "clock.arrow.circlepath")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
