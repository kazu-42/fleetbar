import Charts
import FleetBarCore
import SwiftUI

/// Charts take at most this many points; longer ranges are averaged in
/// buckets, which keeps redrawing cheap.
let chartPointLimit = 300

/// Round-minute ticks for a time axis: every minute over 5 minutes, every
/// 3 over 15, every 10 over an hour. Ticks too close to an edge are left
/// out, where their labels would be cut. A label starts at its tick and
/// runs to the right, so the right edge keeps a label's width free (a
/// tenth of a pane's chart; a twentieth cut "21:49" to "21:…").
func timeTicks(_ span: ClosedRange<Date>) -> [Date] {
    let length = span.upperBound.timeIntervalSince(span.lowerBound)
    guard length > 0 else { return [] }
    let step: TimeInterval = length <= 360 ? 60 : (length <= 1_200 ? 180 : 600)
    let first = (span.lowerBound.timeIntervalSinceReferenceDate / step).rounded(.up) * step
    return stride(from: first, through: span.upperBound.timeIntervalSinceReferenceDate, by: step)
        .map { Date(timeIntervalSinceReferenceDate: $0) }
        .filter { $0.timeIntervalSince(span.lowerBound) > length * 0.03 && span.upperBound.timeIntervalSince($0) > length * 0.1 }
}

/// One series of a history chart.
struct ChartSeries: Identifiable {
    var name: String
    var color: Color
    var value: (HistorySample) -> Double?

    var id: String { name }
}

/// A chart of a host's rounds over the selected range, in Stats' style:
/// gradient-filled areas under thin lines in a light rounded box, the
/// largest value of the range in its top-left corner. Unlike Stats it
/// keeps a time axis and a labelled y axis, and under the pointer shows
/// the exact values and time of the nearest round.
struct HistoryChart: View {
    enum Style {
        /// Filled areas, each from zero (they overlap, not stack).
        case area
        case lines
    }

    var samples: [HistorySample]
    var range: ClosedRange<Date>
    var series: [ChartSeries]
    var style: Style = .area
    var yDomain: ClosedRange<Double>
    var yTicks: [Double]
    /// Axis labels ("50%", "2 MB/s").
    var axisLabel: (Double) -> String
    /// Read-out values, more precise than the axis.
    var valueLabel: (Double) -> String
    /// A dashed reference line, such as the core count.
    var reference: (value: Double, label: String)?
    /// More lines for the read-out, such as the parts of the total.
    var details: ((HistorySample) -> [(color: Color, text: String)])?
    var height: CGFloat = 170

    @State private var selection: Date?

    private struct Point: Identifiable {
        var id: Int
        var series: String
        var color: Color
        var date: Date
        var value: Double
    }

    private var points: [Point] {
        var points: [Point] = []
        for (seriesIndex, item) in series.enumerated() {
            for (index, sample) in samples.enumerated() {
                guard let value = item.value(sample) else { continue }
                points.append(Point(id: seriesIndex * 1_000_000 + index, series: item.name, color: item.color, date: sample.date, value: value))
            }
        }
        return points
    }

    private var selectedSample: HistorySample? {
        guard let selection else { return nil }
        let candidates = samples.filter { sample in series.contains { $0.value(sample) != nil } }
        return candidates.min { abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection)) }
    }

    /// "最大 24.2 MB/s", Stats' corner label: the largest value shown.
    private var maximumLabel: String? {
        let values = samples.flatMap { sample in series.compactMap { $0.value(sample) } }
        guard let largest = values.max() else { return nil }
        return "最大 \(valueLabel(largest))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if series.count > 1 {
                ChartLegend(items: series.map { ($0.color, $0.name) })
            }
            chart
        }
    }

    private var chart: some View {
        Chart {
            ForEach(points) { point in
                if style == .area {
                    AreaMark(
                        x: .value("時刻", point.date),
                        y: .value("値", point.value),
                        series: .value("系列", point.series),
                        stacking: .unstacked
                    )
                    .foregroundStyle(.linearGradient(
                        colors: [point.color.opacity(0.5), point.color.opacity(0.2)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                }
                LineMark(
                    x: .value("時刻", point.date),
                    y: .value("値", point.value),
                    series: .value("系列", point.series)
                )
                .foregroundStyle(point.color)
                .lineStyle(StrokeStyle(lineWidth: style == .area ? 1 : 1.5))
            }
            if let reference {
                RuleMark(y: .value("基準", reference.value))
                    .foregroundStyle(Color.gray)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    // At the top of the axis the label goes below the line.
                    .annotation(position: reference.value >= yDomain.upperBound * 0.9 ? .bottom : .top, alignment: .trailing) {
                        Text(reference.label)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
            }
            if let sample = selectedSample {
                RuleMark(x: .value("時刻", sample.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        ChartReadout(title: sample.date.formatted(StatsFormat.time), rows: readout(sample))
                    }
            }
        }
        .chartXScale(domain: range)
        .chartYScale(domain: yDomain)
        .chartXAxis {
            AxisMarks(values: timeTicks(range)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            }
        }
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

    private func readout(_ sample: HistorySample) -> [(color: Color, text: String)] {
        var rows = series.compactMap { item in
            item.value(sample).map { (item.color, "\(item.name)  \(valueLabel($0))") }
        }
        if let details {
            rows += details(sample)
        }
        return rows
    }
}

/// Upload above the middle and download below it over the range, each
/// half to its own round bound (Stats' network chart, wider and with
/// axes), the exact rates under the pointer.
struct MirroredRateChart: View {
    var samples: [HistorySample]
    var range: ClosedRange<Date>
    var upper: (name: String, color: Color, value: (HistorySample) -> Double?)
    var lower: (name: String, color: Color, value: (HistorySample) -> Double?)
    var height: CGFloat = 190

    @State private var selection: Date?

    private struct Point: Identifiable {
        var id: Int
        var upper: Bool
        var date: Date
        /// -1 to 1: the share of its half's bound, below the middle negative.
        var position: Double
    }

    var body: some View {
        let scale = MirroredScale(upper: samples.compactMap(upper.value), lower: samples.compactMap(lower.value))
        VStack(alignment: .leading, spacing: 4) {
            ChartLegend(items: [(upper.color, upper.name), (lower.color, lower.name)])
            chart(scale)
        }
    }

    private func points(_ scale: MirroredScale) -> [Point] {
        var points: [Point] = []
        for (index, sample) in samples.enumerated() {
            if let value = upper.value(sample) {
                points.append(Point(id: index * 2, upper: true, date: sample.date, position: scale.upperFraction(value)))
            }
            if let value = lower.value(sample) {
                points.append(Point(id: index * 2 + 1, upper: false, date: sample.date, position: -scale.lowerFraction(value)))
            }
        }
        return points
    }

    private func chart(_ scale: MirroredScale) -> some View {
        Chart {
            ForEach(points(scale)) { point in
                let color = point.upper ? upper.color : lower.color
                AreaMark(
                    x: .value("時刻", point.date),
                    yStart: .value("中央", 0),
                    yEnd: .value("値", point.position),
                    series: .value("系列", point.upper ? upper.name : lower.name)
                )
                .foregroundStyle(color.opacity(0.45))
                LineMark(
                    x: .value("時刻", point.date),
                    y: .value("値", point.position),
                    series: .value("系列", point.upper ? upper.name : lower.name)
                )
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1))
            }
            RuleMark(y: .value("中央", 0))
                .foregroundStyle(Color.secondary.opacity(0.3))
                .lineStyle(StrokeStyle(lineWidth: 0.5))
            if let sample = selected {
                RuleMark(x: .value("時刻", sample.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        ChartReadout(title: sample.date.formatted(StatsFormat.time), rows: [
                            (upper.color, "\(upper.name)  \(upper.value(sample).map { Format.rate(Int($0.rounded())) } ?? "—")"),
                            (lower.color, "\(lower.name)  \(lower.value(sample).map { Format.rate(Int($0.rounded())) } ?? "—")"),
                        ])
                    }
            }
        }
        .chartXScale(domain: range)
        .chartYScale(domain: -1 ... 1)
        .chartXAxis {
            AxisMarks(values: timeTicks(range)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            }
        }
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

    private var selected: HistorySample? {
        guard let selection else { return nil }
        let candidates = samples.filter { upper.value($0) != nil || lower.value($0) != nil }
        return candidates.min { abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection)) }
    }
}

/// Coloured squares naming a chart's series.
struct ChartLegend: View {
    let items: [(color: Color, name: String)]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(items.indices, id: \.self) { index in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(items[index].color)
                        .frame(width: 8, height: 8)
                    Text(items[index].name)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The exact values under the pointer, in a box like Stats' tooltips.
struct ChartReadout: View {
    var title: String
    var rows: [(color: Color, text: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.semibold)
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(rows[index].color).frame(width: 7, height: 7)
                    Text(rows[index].text)
                }
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
    }
}

/// A section of a detail pane as Stats v3's monitoring pane draws it: the
/// title and an optional line of explanation over a light rounded box
/// with the content.
struct PaneSection<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
                if let note {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 4)
            PaneBox {
                content
            }
        }
    }
}

/// The light rounded box of Stats v3's monitoring pane.
struct PaneBox<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StatsPalette.paneBox, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(StatsPalette.paneBorder, lineWidth: 1))
    }
}

/// Figures as Stats' detail rows.
struct FigureList: View {
    let figures: [Figure]
    var compact = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(figures) { figure in
                StatsRow(color: figure.color, label: figure.label, value: figure.value, help: figure.help, compact: compact)
            }
        }
    }
}
