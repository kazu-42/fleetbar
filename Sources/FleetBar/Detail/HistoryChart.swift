import Charts
import FleetBarCore
import SwiftUI

/// Round-minute ticks for a time axis: every minute over 5 minutes, every
/// 3 over 15, every 10 over an hour. Ticks too close to an edge are left
/// out, where their labels would be cut.
func timeTicks(_ span: ClosedRange<Date>) -> [Date] {
    let length = span.upperBound.timeIntervalSince(span.lowerBound)
    guard length > 0 else { return [] }
    let step: TimeInterval = length <= 360 ? 60 : (length <= 1_200 ? 180 : 600)
    let first = (span.lowerBound.timeIntervalSinceReferenceDate / step).rounded(.up) * step
    return stride(from: first, through: span.upperBound.timeIntervalSinceReferenceDate, by: step)
        .map { Date(timeIntervalSinceReferenceDate: $0) }
        .filter { $0.timeIntervalSince(span.lowerBound) > length * 0.03 && span.upperBound.timeIntervalSince($0) > length * 0.05 }
}

/// One line or area of a history chart.
struct ChartSeries: Identifiable {
    var name: String
    var color: Color
    var value: (HistorySample) -> Double?

    var id: String { name }
}

/// A chart of a host's rounds over the selected range: time on x, a
/// labelled y axis with its unit, and under the pointer the exact values
/// and time of the nearest round.
struct HistoryChart: View {
    enum Style {
        case lines
        case stacked
    }

    var samples: [HistorySample]
    var range: ClosedRange<Date>
    var series: [ChartSeries]
    var style: Style = .lines
    var yDomain: ClosedRange<Double>
    var yTicks: [Double]
    /// Axis labels ("50%", "2 MB/s").
    var axisLabel: (Double) -> String
    /// Read-out values, more precise than the axis.
    var valueLabel: (Double) -> String
    /// A dashed reference line, such as the core count.
    var reference: (value: Double, label: String)?
    var height: CGFloat = 170

    @State private var selection: Date?

    private struct Point: Identifiable {
        var id: Int
        var series: String
        var date: Date
        var value: Double
    }

    private var points: [Point] {
        var points: [Point] = []
        for (seriesIndex, item) in series.enumerated() {
            for (index, sample) in samples.enumerated() {
                guard let value = item.value(sample) else { continue }
                points.append(Point(id: seriesIndex * 1_000_000 + index, series: item.name, date: sample.date, value: value))
            }
        }
        return points
    }

    private var selectedSample: HistorySample? {
        guard let selection else { return nil }
        let candidates = samples.filter { sample in series.contains { $0.value(sample) != nil } }
        return candidates.min { abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection)) }
    }

    var body: some View {
        Chart {
            ForEach(points) { point in
                if style == .stacked {
                    AreaMark(
                        x: .value("時刻", point.date),
                        y: .value("値", point.value),
                        stacking: .standard
                    )
                    .foregroundStyle(by: .value("系列", point.series))
                } else {
                    LineMark(
                        x: .value("時刻", point.date),
                        y: .value("値", point.value),
                        series: .value("系列", point.series)
                    )
                    .foregroundStyle(by: .value("系列", point.series))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
            }
            if let reference {
                RuleMark(y: .value("基準", reference.value))
                    .foregroundStyle(Color.gray)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    // At the top of the axis the label goes below the line,
                    // clear of the legend.
                    .annotation(position: reference.value >= yDomain.upperBound * 0.9 ? .bottom : .top, alignment: .leading) {
                        Text(reference.label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
            }
            if let sample = selectedSample {
                RuleMark(x: .value("時刻", sample.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        ChartReadout(title: sample.date.formatted(HostCardView.timeFormat), rows: series.compactMap { item in
                            item.value(sample).map { (item.color, "\(item.name)  \(valueLabel($0))") }
                        })
                    }
            }
        }
        .chartForegroundStyleScale(domain: series.map(\.name), range: series.map(\.color))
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
        .chartXSelection(value: $selection)
        .chartLegend(position: .top, alignment: .leading, spacing: 6)
        .frame(height: height)
    }
}

/// The exact values under the pointer.
struct ChartReadout: View {
    var title: String
    var rows: [(color: Color, text: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.semibold)
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 4) {
                    Circle().fill(rows[index].color).frame(width: 6, height: 6)
                    Text(rows[index].text)
                }
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
    }
}

/// A section heading with what the chart shows and in which unit.
struct DetailHeading: View {
    var title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            if let subtitle {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
