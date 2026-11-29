import Charts
import FleetBarCore
import SwiftUI

struct NetworkSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        let peak = points.compactMap { sample in [sample.receive, sample.transmit].compactMap { $0 }.max() }.max() ?? 0
        let scale = ChartScale.rate(maximum: peak)
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                DetailHeading(title: "通信量", subtitle: "物理インターフェースの合計（トンネルや仮想インターフェースは二重に数えないため除外）")
                HistoryChart(
                    samples: points,
                    range: span,
                    series: [
                        ChartSeries(name: "受信 ↓", color: HostCardView.receiveColor) { $0.receive },
                        ChartSeries(name: "送信 ↑", color: HostCardView.transmitColor) { $0.transmit },
                    ],
                    yDomain: 0 ... scale.upperBound,
                    yTicks: scale.ticks,
                    axisLabel: scale.label,
                    valueLabel: { Format.rate(Int($0.rounded())) }
                )
            }
            interfaces
            ConnectionHistory(samples: samples, span: span, isLocal: detail.host.isLocal)
        }
    }

    private struct InterfaceRow: Identifiable {
        var device: String
        var isPhysical: Bool
        var receive: Int
        var transmit: Int
        var received: Double
        var sent: Double
        var id: String { device }
        var kind: String { isPhysical ? "物理" : "仮想・トンネル" }
    }

    private func interfaceRows() -> [InterfaceRow] {
        let totals = detail.history.interfaceTotals
        var rows: [InterfaceRow] = []
        for interface in detail.reading?.interfaces ?? [] {
            let total = totals[interface.device] ?? InterfaceTotal()
            let row = InterfaceRow(
                device: interface.device,
                isPhysical: interface.isPhysical,
                receive: interface.receive,
                transmit: interface.transmit,
                received: total.received,
                sent: total.sent
            )
            // Idle virtual interfaces (dozens of utun and llw) say nothing.
            if row.isPhysical || row.received + row.sent > 0 || row.receive + row.transmit > 0 {
                rows.append(row)
            }
        }
        return rows.sorted { lhs, rhs in
            if lhs.isPhysical != rhs.isPhysical { return lhs.isPhysical }
            return lhs.received + lhs.sent > rhs.received + rhs.sent
        }
    }

    @ViewBuilder
    private var interfaces: some View {
        let rows = interfaceRows()
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(title: "インターフェース", subtitle: "現在の速度と、FleetBar の起動後に流れた量（ラウンドごとの速度×間隔の合計）")
            if rows.isEmpty {
                Text("インターフェースの値はまだありません。").font(.callout).foregroundStyle(.secondary)
            } else {
                Table(rows) {
                    TableColumn("名前", value: \.device)
                        .width(min: 70, ideal: 90)
                    TableColumn("種類", value: \.kind)
                        .width(min: 70, ideal: 100)
                    TableColumn("受信 ↓") { row in Text(Format.rate(row.receive)).monospacedDigit() }
                        .width(min: 70, ideal: 90)
                    TableColumn("送信 ↑") { row in Text(Format.rate(row.transmit)).monospacedDigit() }
                        .width(min: 70, ideal: 90)
                    TableColumn("受信の合計") { row in Text(Format.bytes(row.received)).monospacedDigit() }
                        .width(min: 80, ideal: 100)
                    TableColumn("送信の合計") { row in Text(Format.bytes(row.sent)).monospacedDigit() }
                        .width(min: 80, ideal: 100)
                }
                .frame(height: CGFloat(min(rows.count, 8)) * 26 + 36)
            }
        }
    }
}

/// Every round of the range: whether the host answered, as a strip of
/// marks, and how long the round took, so drops and slow periods show.
struct ConnectionHistory: View {
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    let isLocal: Bool
    @State private var selection: Date?

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        let failures = samples.filter { !$0.answered }.count
        let trips = samples.filter(\.answered).map(\.roundTrip)
        let mean = trips.isEmpty ? 0 : trips.reduce(0, +) / Double(trips.count)
        let slowest = trips.max() ?? 0
        let scale = ChartScale.linear(maximum: slowest * 1_000, unit: "ms", floor: 10)
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(
                title: "接続の履歴",
                subtitle: isLocal
                    ? "このMacはローカルで読むので失敗しません。所要時間はラウンドの処理時間です"
                    : "ラウンドごとに応答したか（緑）・しなかったか（赤）と、ssh のコマンドが戻るまでの時間"
            )
            Text("この期間 \(samples.count) 回のうち応答なし \(failures) 回 · 平均 \(milliseconds(mean)) · 最長 \(milliseconds(slowest))")
                .font(.callout)
                .monospacedDigit()
            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { _, sample in
                    RectangleMark(x: .value("時刻", sample.date), yStart: .value("下", 0), yEnd: .value("上", 1), width: 3)
                        .foregroundStyle(sample.answered ? Color.green.opacity(0.7) : Color.red)
                }
                if let sample = nearest(points) {
                    RuleMark(x: .value("時刻", sample.date))
                        .foregroundStyle(Color.secondary.opacity(0.5))
                        .annotation(position: .trailing, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            ChartReadout(
                                title: sample.date.formatted(HostCardView.timeFormat),
                                rows: [(sample.answered ? .green : .red, sample.answered ? "応答あり  \(milliseconds(sample.roundTrip))" : "応答なし")]
                            )
                        }
                }
            }
            .chartXScale(domain: span)
            .chartYScale(domain: 0 ... 1)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: timeTicks(span)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                }
            }
            .chartXSelection(value: $selection)
            .frame(height: 54)
            HistoryChart(
                samples: points.filter(\.answered),
                range: span,
                series: [ChartSeries(name: "所要時間", color: .indigo) { $0.roundTrip * 1_000 }],
                yDomain: 0 ... scale.upperBound,
                yTicks: scale.ticks,
                axisLabel: scale.label,
                valueLabel: { String(format: "%.0f ms", $0) },
                height: 140
            )
        }
    }

    private func nearest(_ points: [HistorySample]) -> HistorySample? {
        guard let selection else { return nil }
        return points.min { abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection)) }
    }

    private func milliseconds(_ seconds: Double) -> String {
        String(format: "%.0f ms", seconds * 1_000)
    }
}
