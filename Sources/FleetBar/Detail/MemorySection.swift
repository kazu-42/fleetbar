import Charts
import FleetBarCore
import SwiftUI

struct MemorySection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    let range: HistoryRange
    let now: Date

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        let findings = LeakDetector.analyze(detail.history.processMemory(in: range, now: now), range: range.seconds)
        VStack(alignment: .leading, spacing: 22) {
            if let reading = detail.reading {
                summary(reading)
                if let breakdown = reading.memoryBreakdown {
                    BreakdownBar(breakdown: breakdown, total: reading.memoryTotalBytes, date: reading.date)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                let total = detail.reading?.memoryTotalBytes ?? points.compactMap(\.memoryTotal).max() ?? 0
                let scale = ChartScale.bytes(maximum: total)
                DetailHeading(title: "使用メモリの推移", subtitle: "物理メモリ \(Format.shortBytes(total)) のうち使用済みの量とスワップ")
                HistoryChart(
                    samples: points,
                    range: span,
                    series: [
                        ChartSeries(name: "使用済み", color: .blue) { $0.memoryUsed },
                        ChartSeries(name: "スワップ", color: .orange) { $0.swapUsed },
                    ],
                    yDomain: 0 ... max(total, 1),
                    yTicks: scale.ticks.filter { $0 <= total },
                    axisLabel: scale.label,
                    valueLabel: Format.bytes,
                    reference: total > 0 ? (total, "物理メモリ \(Format.shortBytes(total))") : nil
                )
            }
            suspects(findings)
            ProcessTableView(
                title: "メモリ上位プロセス（RSS）",
                table: detail.reading?.processTable,
                order: .memory,
                isLocal: detail.host.isLocal,
                findings: findings
            )
        }
    }

    private func summary(_ reading: HostReading) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text("使用済み").foregroundStyle(.secondary)
                UsageBar(fraction: reading.memoryFraction, width: 220)
                Text(Format.gibibytes(used: reading.memoryUsedBytes, total: reading.memoryTotalBytes))
                    .monospacedDigit()
            }
            GridRow {
                Text("スワップ").foregroundStyle(.secondary)
                UsageBar(fraction: reading.swapTotalBytes > 0 ? reading.swapUsedBytes / reading.swapTotalBytes : 0, width: 220)
                Text("\(Format.bytes(reading.swapUsedBytes)) / \(Format.bytes(reading.swapTotalBytes))")
                    .monospacedDigit()
            }
            if let pressure = reading.memoryBreakdown?.pressure {
                GridRow {
                    Text("メモリプレッシャー").foregroundStyle(.secondary)
                    Label(pressure.label, systemImage: "gauge.with.dots.needle.33percent")
                        .foregroundStyle(pressure.color)
                        .gridCellColumns(2)
                        .help("macOS のメモリプレッシャー（kern.memorystatus_vm_pressure_level）")
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private func suspects(_ findings: [ProcessKey: LeakFinding]) -> some View {
        let rising = findings.values.filter(\.rising).sorted { $0.change > $1.change }
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(
                title: "リークの疑い",
                subtitle: "この期間に常駐メモリが増え続けたプロセス。短いスパイクや再起動（PID が変わる）は数えません"
            )
            if rising.isEmpty {
                Label("増え続けているプロセスはありません", systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rising, id: \.key) { finding in
                    Label {
                        Text(verbatim: "\(finding.key.command)（PID \(finding.key.pid)）  \(Format.shortBytes(finding.first)) → \(Format.shortBytes(finding.last))（\(Format.signedBytes(finding.change))）")
                            .monospacedDigit()
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                }
            }
        }
    }
}

/// The parts of memory as one horizontal bar, in the platform's own terms.
struct BreakdownBar: View {
    let breakdown: MemoryBreakdown
    let total: Double
    let date: Date
    @State private var selection: Double?

    private struct Segment: Identifiable {
        var kind: MemoryBreakdown.Kind
        var start: Double
        var end: Double
        var id: MemoryBreakdown.Kind { kind }
    }

    /// The parts that add up to the physical memory, in order; Linux's
    /// "available" overlaps the others and is listed but not drawn.
    private var segments: [Segment] {
        var start = 0.0
        return breakdown.parts.filter { $0.kind != .available }.map { part in
            defer { start += part.bytes }
            return Segment(kind: part.kind, start: start, end: start + part.bytes)
        }
    }

    var body: some View {
        let bound = max(total, segments.last?.end ?? 0, 1)
        let scale = ChartScale.bytes(maximum: bound)
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(title: "内訳", subtitle: "\(date.formatted(HostCardView.timeFormat)) のラウンド")
            Chart {
                ForEach(segments) { segment in
                    BarMark(xStart: .value("開始", segment.start), xEnd: .value("終了", segment.end), y: .value("メモリ", "物理メモリ"))
                        .foregroundStyle(by: .value("内訳", segment.kind.label))
                }
                if let selection, let segment = segments.first(where: { $0.start <= selection && selection < $0.end }) {
                    RuleMark(x: .value("位置", selection))
                        .foregroundStyle(Color.secondary.opacity(0.4))
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            ChartReadout(title: segment.kind.label, rows: [(segment.kind.color, Format.bytes(segment.end - segment.start))])
                        }
                }
            }
            .chartForegroundStyleScale(domain: segments.map(\.kind.label), range: segments.map(\.kind.color))
            .chartXScale(domain: 0 ... bound)
            .chartXAxis {
                AxisMarks(values: scale.ticks.filter { $0 <= bound }) { value in
                    AxisGridLine()
                    AxisValueLabel { Text(scale.label(value.as(Double.self) ?? 0)) }
                }
            }
            .chartYAxis(.hidden)
            .chartXSelection(value: $selection)
            .chartLegend(position: .bottom, alignment: .leading)
            .frame(height: 90)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 3) {
                ForEach(breakdown.parts) { part in
                    GridRow {
                        HStack(spacing: 4) {
                            Circle().fill(part.kind.color).frame(width: 7, height: 7)
                            Text(part.kind.label)
                        }
                        Text(Format.bytes(part.bytes)).monospacedDigit()
                    }
                }
            }
            .font(.callout)
        }
    }
}
