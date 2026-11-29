import Charts
import FleetBarCore
import SwiftUI

/// Charts take at most this many points; longer ranges are averaged in
/// buckets, which keeps redrawing cheap.
let chartPointLimit = 300

struct CPUSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                DetailHeading(title: "CPU 使用率", subtitle: "すべてのコアに対する割合（0〜100%）。内訳は積み上げ")
                HistoryChart(
                    samples: points,
                    range: span,
                    series: cpuSeries(points),
                    style: hasBreakdown(points) ? .stacked : .lines,
                    yDomain: 0 ... 100,
                    yTicks: [0, 25, 50, 75, 100],
                    axisLabel: { "\(Int($0))%" },
                    valueLabel: { String(format: "%.1f%%", $0) }
                )
            }
            CoreBars(usage: detail.reading?.coreUsage ?? [], date: detail.reading?.date)
            VStack(alignment: .leading, spacing: 6) {
                let cores = detail.reading?.cores
                let peak = points.compactMap { [$0.load1, $0.load5, $0.load15].compactMap { $0 }.max() }.max() ?? 0
                let scale = ChartScale.linear(maximum: max(peak, Double(cores ?? 1) * 1.1))
                DetailHeading(title: "ロードアベレージ", subtitle: "1分・5分・15分の平均。破線はコア数で、超えると処理が待たされています")
                HistoryChart(
                    samples: points,
                    range: span,
                    series: [
                        ChartSeries(name: "1分", color: .blue) { $0.load1 },
                        ChartSeries(name: "5分", color: .orange) { $0.load5 },
                        ChartSeries(name: "15分", color: .purple) { $0.load15 },
                    ],
                    yDomain: 0 ... scale.upperBound,
                    yTicks: scale.ticks,
                    axisLabel: scale.label,
                    valueLabel: { String(format: "%.2f", $0) },
                    reference: cores.map { (Double($0), "コア数 \($0)") }
                )
            }
            ProcessTableView(
                title: "CPU 上位プロセス",
                table: detail.reading?.processTable,
                order: .cpu,
                isLocal: detail.host.isLocal
            )
        }
    }

    private func hasBreakdown(_ points: [HistorySample]) -> Bool {
        points.contains { $0.cpuUser != nil }
    }

    private func cpuSeries(_ points: [HistorySample]) -> [ChartSeries] {
        guard hasBreakdown(points) else {
            return [ChartSeries(name: "合計", color: .blue) { $0.cpu }]
        }
        var series = [
            ChartSeries(name: "ユーザー", color: .blue) { $0.cpuUser },
            ChartSeries(name: "システム", color: .red) { $0.cpuSystem },
        ]
        if points.contains(where: { $0.cpuIOWait != nil }) {
            series.append(ChartSeries(name: "I/O 待ち", color: .orange) { $0.cpuIOWait })
        }
        if points.contains(where: { ($0.cpuNice ?? 0) > 0.05 }) {
            series.append(ChartSeries(name: "nice", color: .green) { $0.cpuNice })
        }
        return series
    }
}

/// The busy share of each logical CPU in the last round.
struct CoreBars: View {
    let usage: [Double]
    let date: Date?
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(
                title: "コア別",
                subtitle: date.map { "各論理コアの使用率（0〜100%）、\($0.formatted(HostCardView.timeFormat)) のラウンド" } ?? "各論理コアの使用率（0〜100%）"
            )
            if usage.isEmpty {
                Text("このホストではコア別の値を取得できません（ssh 越しの Mac は全体の値だけです）。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(Array(usage.enumerated()), id: \.offset) { index, value in
                        BarMark(x: .value("コア", "\(index)"), y: .value("使用率", value))
                            .foregroundStyle(value >= 90 ? Color.red : (value >= 70 ? .orange : .accentColor))
                    }
                    if let selection, let index = Int(selection), usage.indices.contains(index) {
                        RuleMark(x: .value("コア", selection))
                            .foregroundStyle(Color.secondary.opacity(0.4))
                            .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                ChartReadout(
                                    title: "コア \(index)" + (date.map { "  \($0.formatted(HostCardView.timeFormat))" } ?? ""),
                                    rows: [(.accentColor, String(format: "%.1f%%", usage[index]))]
                                )
                            }
                    }
                }
                .chartYScale(domain: 0 ... 100)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                        AxisGridLine()
                        AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
                    }
                }
                .chartXAxisLabel("コア番号")
                .chartXSelection(value: $selection)
                .frame(height: 150)
            }
        }
    }
}

/// One process in a detail table.
struct ProcessRow: Identifiable {
    var pid: Int
    var name: String
    var user: String
    var cpu: Double
    var resident: Double
    var commandLine: String
    /// Resident memory change over the range, and whether it keeps rising.
    var change: Double?
    var rising: Bool

    var id: Int { pid }
    var risingRank: Int { rising ? 1 : 0 }
    var changeValue: Double { change ?? 0 }
}

/// A sortable table of a host's busiest processes.
struct ProcessTableView: View {
    enum Order {
        case cpu
        case memory
    }

    let title: String
    let table: ProcessTable?
    let order: Order
    let isLocal: Bool
    var findings: [ProcessKey: LeakFinding] = [:]

    @State private var sortOrder: [KeyPathComparator<ProcessRow>] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DetailHeading(title: title, subtitle: source)
            if let rows = rows, !rows.isEmpty {
                let sorted = rows.sorted(using: sortOrder.isEmpty ? defaultOrder : sortOrder)
                Group {
                    // Columns cannot be conditional before macOS 14.4.
                    if order == .cpu {
                        Table(sorted, sortOrder: $sortOrder) {
                            TableColumn("PID", value: \.pid) { row in pidCell(row) }
                                .width(min: 50, ideal: 64, max: 80)
                            TableColumn("名前", value: \.name) { row in nameCell(row) }
                                .width(min: 120, ideal: 260)
                            TableColumn("ユーザー", value: \.user)
                                .width(min: 60, ideal: 90, max: 140)
                            TableColumn("%CPU", value: \.cpu) { row in cpuCell(row) }
                                .width(min: 50, ideal: 64, max: 80)
                            TableColumn("RSS", value: \.resident) { row in residentCell(row) }
                                .width(min: 60, ideal: 80, max: 100)
                        }
                    } else {
                        Table(sorted, sortOrder: $sortOrder) {
                            TableColumn("PID", value: \.pid) { row in pidCell(row) }
                                .width(min: 50, ideal: 64, max: 80)
                            TableColumn("名前", value: \.name) { row in nameCell(row) }
                                .width(min: 120, ideal: 240)
                            TableColumn("ユーザー", value: \.user)
                                .width(min: 60, ideal: 90, max: 140)
                            TableColumn("RSS", value: \.resident) { row in residentCell(row) }
                                .width(min: 60, ideal: 80, max: 100)
                            TableColumn("期間中の変化", value: \.changeValue) { row in
                                Text(row.change.map(Format.signedBytes) ?? "—")
                                    .monospacedDigit()
                                    .foregroundStyle(row.rising ? .orange : .primary)
                            }
                            .width(min: 70, ideal: 100, max: 120)
                            TableColumn("%CPU", value: \.cpu) { row in cpuCell(row) }
                                .width(min: 50, ideal: 64, max: 80)
                        }
                    }
                }
                .frame(height: CGFloat(rows.count) * 26 + 36)
            } else {
                Text("プロセスの一覧はまだありません。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pidCell(_ row: ProcessRow) -> some View {
        Text(String(row.pid)).monospacedDigit()
    }

    private func nameCell(_ row: ProcessRow) -> some View {
        HStack(spacing: 4) {
            if row.rising {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("常駐メモリが増え続けています（リークの疑い）")
            }
            Text(row.name)
        }
        .help(row.commandLine)
    }

    private func cpuCell(_ row: ProcessRow) -> some View {
        Text(String(format: "%.1f", row.cpu)).monospacedDigit()
    }

    private func residentCell(_ row: ProcessRow) -> some View {
        Text(Format.shortBytes(row.resident)).monospacedDigit()
    }

    private var defaultOrder: [KeyPathComparator<ProcessRow>] {
        order == .cpu ? [KeyPathComparator(\.cpu, order: .reverse)] : [KeyPathComparator(\.resident, order: .reverse)]
    }

    private var rows: [ProcessRow]? {
        guard let table else { return nil }
        let processes = order == .cpu ? table.byCPU : table.byMemory
        return processes.map { process in
            let finding = findings[ProcessKey(pid: process.pid, command: process.command)]
            return ProcessRow(
                pid: process.pid,
                name: process.command,
                user: process.user,
                cpu: process.cpuPercent,
                resident: process.residentBytes ?? 0,
                commandLine: process.commandLine ?? process.command,
                change: finding?.change,
                rising: finding?.rising ?? false
            )
        }
    }

    /// Where the list comes from and what %CPU means.
    private var source: String {
        let share = "%CPU は1コアを使い切ると100%。名前にポインタを置くとコマンドライン全体が出ます。"
        guard let table else { return share }
        let time = table.date.formatted(HostCardView.timeFormat)
        if !table.allUsers {
            return "このユーザーのプロセスだけ（\(time)）。" + share
        }
        if isLocal {
            return "すべてのユーザーのプロセス（/bin/ps、5秒ごと、\(time) 時点）。" + share
        }
        return "すべてのユーザーのプロセス（ssh 越しの ps、\(time) 時点）。" + share
    }
}
