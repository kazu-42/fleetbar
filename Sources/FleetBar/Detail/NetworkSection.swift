import Charts
import FleetBarCore
import SwiftUI

/// The network pane: the current rates in large type, the mirrored
/// history, the connection history and the interfaces.
struct NetworkSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 14) {
            if let reading = detail.reading {
                PaneBox { NetworkDashboard(reading: reading) }
            }
            PaneSection(title: "使用率の履歴", note: "物理インターフェースの合計。上が送信、下が受信で、それぞれの最大に合わせた目盛りです") {
                MirroredRateChart(
                    samples: points,
                    range: span,
                    upper: ("送信", StatsPalette.upload, { $0.transmit }),
                    lower: ("受信", StatsPalette.download, { $0.receive })
                )
            }
            ConnectionHistory(samples: samples, span: span, isLocal: detail.host.isLocal)
            details
            interfaces
        }
    }

    /// Stats' interface section: the interface and whether it is up, its
    /// address, the traffic since FleetBar started and, for a server, the
    /// latency and jitter of the rounds.
    private var details: some View {
        let answered = detail.consecutiveFailures == 0 && detail.reading != nil
        let physical = (detail.reading?.interfaces ?? []).filter(\.isPhysical).map(\.device)
        let totals = physical.reduce(InterfaceTotal()) { sum, device in
            let total = detail.history.interfaceTotals[device] ?? InterfaceTotal()
            return InterfaceTotal(received: sum.received + total.received, sent: sum.sent + total.sent)
        }
        let rows = Figures.interface(
            detail.reading,
            answered: answered,
            latency: LatencySummary.of(samples),
            isLocal: detail.host.isLocal
        )
        return PaneSection(
            title: "詳細",
            note: detail.host.isLocal ? "外部のサービスに問い合わせる公開 IP は表示しません" : "レイテンシとジッターはこの期間のラウンドの往復時間から（外部のサービスには問い合わせません）"
        ) {
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 0) {
                    let isUp = detail.reading?.primaryInterface?.isUp ?? answered
                    StatsChipRow(label: "状態", chip: isUp ? "UP" : "DOWN", ok: isUp)
                    FigureList(figures: rows)
                }
                .frame(maxWidth: 320)
                VStack(spacing: 0) {
                    StatsRow(color: StatsPalette.upload, label: "送信の合計", value: Format.bytes(totals.sent), help: "FleetBar の起動後に物理インターフェースで送った量")
                    StatsRow(color: StatsPalette.download, label: "受信の合計", value: Format.bytes(totals.received), help: "FleetBar の起動後に物理インターフェースで受けた量")
                }
                .frame(maxWidth: 320)
            }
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

    private var interfaces: some View {
        let rows = interfaceRows()
        return PaneSection(title: "インターフェースごと", note: "現在の速度と、FleetBar の起動後に流れた量（ラウンドごとの速度×間隔の合計）") {
            if rows.isEmpty {
                Text("インターフェースの値はまだありません。").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Table(rows) {
                    TableColumn("名前", value: \.device)
                        .width(min: 70, ideal: 90)
                    TableColumn("種類", value: \.kind)
                        .width(min: 70, ideal: 100)
                    TableColumn("送信") { row in Text(Format.rate(row.transmit)).monospacedDigit() }
                        .width(min: 70, ideal: 90)
                    TableColumn("受信") { row in Text(Format.rate(row.receive)).monospacedDigit() }
                        .width(min: 70, ideal: 90)
                    TableColumn("送信の合計") { row in Text(Format.bytes(row.sent)).monospacedDigit() }
                        .width(min: 80, ideal: 100)
                    TableColumn("受信の合計") { row in Text(Format.bytes(row.received)).monospacedDigit() }
                        .width(min: 80, ideal: 100)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .frame(height: CGFloat(min(rows.count, 8)) * 26 + 44)
            }
        }
    }
}

/// Stats' network dashboard: download and upload in large type, each over
/// a coloured dot and its name.
struct NetworkDashboard: View {
    let reading: HostReading

    var body: some View {
        HStack(spacing: 0) {
            Self.rate(reading.receiveBytesPerSecond, name: "ダウンロード", color: StatsPalette.download)
            Self.rate(reading.transmitBytesPerSecond, name: "アップロード", color: StatsPalette.upload)
        }
        .frame(height: 70)
    }

    /// A rate in large type over a coloured dot and its name.
    static func rate(_ value: Int?, name: String, color: Color) -> some View {
        let parts = Self.split(value.map(Format.rate) ?? "— B/s")
        return VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(parts.number)
                    .font(.system(size: 26, weight: .light))
                    .monospacedDigit()
                Text(parts.unit)
                    .font(.system(size: 12, weight: .light))
            }
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// "12 KB/s" into "12" and "KB/s".
    static func split(_ text: String) -> (number: String, unit: String) {
        guard let space = text.lastIndex(of: " ") else { return (text, "") }
        return (String(text[..<space]), String(text[text.index(after: space)...]))
    }
}

/// Every round of the range: whether the host answered, as Stats' grid of
/// small squares, and how long the round took, so drops and slow periods
/// show.
struct ConnectionHistory: View {
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    let isLocal: Bool

    /// Columns of the grid over the range; three rows as in Stats.
    static let gridColumns = 60

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        let failures = samples.filter { !$0.answered }.count
        let trips = samples.filter(\.answered).map(\.roundTrip)
        let mean = trips.isEmpty ? 0 : trips.reduce(0, +) / Double(trips.count)
        let slowest = trips.max() ?? 0
        let scale = ChartScale.linear(maximum: slowest * 1_000, unit: "ms", floor: 10)
        let bucket = span.upperBound.timeIntervalSince(span.lowerBound) / Double(Self.gridColumns * 3)
        PaneSection(
            title: "接続の履歴",
            note: isLocal
                ? "このMacはローカルで読むので失敗しません。所要時間はラウンドの処理時間です"
                : "ひとマスが約\(Int(bucket.rounded()))秒。緑は応答、赤は応答なしのラウンドを含みます"
        ) {
            ConnectivityGridView(cells: ConnectivityGrid.buckets(samples, span: span, count: Self.gridColumns * 3))
                .frame(height: 22)
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 0) {
                    StatsChipRow(label: "状態", chip: samples.last?.answered == false ? "DOWN" : "UP", ok: samples.last?.answered != false)
                    StatsRow(label: "この期間のラウンド", value: "\(samples.count) 回")
                    StatsRow(label: "応答なし", value: "\(failures) 回")
                }
                .frame(maxWidth: 300)
                VStack(spacing: 0) {
                    StatsRow(label: isLocal ? "処理時間（平均）" : "往復時間（平均）", value: Self.milliseconds(mean))
                    StatsRow(label: isLocal ? "処理時間（最長）" : "往復時間（最長）", value: Self.milliseconds(slowest))
                }
                .frame(maxWidth: 300)
            }
            HistoryChart(
                samples: points.filter(\.answered),
                range: span,
                series: [ChartSeries(name: isLocal ? "処理時間" : "往復時間", color: StatsPalette.performance) { $0.roundTrip * 1_000 }],
                yDomain: 0 ... scale.upperBound,
                yTicks: scale.ticks,
                axisLabel: scale.label,
                valueLabel: { String(format: "%.0f ms", $0) },
                height: 130
            )
        }
    }

    static func milliseconds(_ seconds: Double) -> String {
        String(format: "%.0f ms", seconds * 1_000)
    }
}
