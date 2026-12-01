import Charts
import FleetBarCore
import SwiftUI

/// The CPU pane: the dashboard ring and figures, the usage history, the
/// load of each core, the load averages and the busiest processes.
struct CPUSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    /// 24 hours or 7 days: the buckets, drawn instead of the rounds.
    var long: LongRangeHistory?

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 14) {
            if let reading = detail.reading {
                PaneBox { dashboard(reading) }
            }
            PaneSection(title: "使用率の履歴", note: long.map { "すべてのコアに対する割合（0〜100%）。" + $0.legend } ?? "すべてのコアに対する割合（0〜100%）。ポインタを置くとシステムとユーザーの内訳が出ます") {
                usageChart(points)
            }
            CoreBars(usage: detail.reading?.coreUsage ?? [], kinds: detail.reading?.coreKinds ?? [], date: detail.reading?.date)
            PaneSection(title: "平均負荷の履歴", note: "1分・5分・15分の平均。破線はコア数で、超えると処理が待たされています" + (long.map { "。" + $0.legend } ?? "")) {
                loadChart(points)
            }
            if long == nil {
                ProcessTableView(
                    title: "上位プロセス",
                    table: detail.reading?.processTable,
                    order: .cpu,
                    isLocal: detail.host.isLocal
                )
            } else {
                LongRangeNote(title: "上位プロセス", text: LongRangeHistory.processNote)
            }
        }
    }

    @ViewBuilder
    private func usageChart(_ points: [HistorySample]) -> some View {
        if let long {
            BucketChart(
                buckets: long.chart,
                span: span,
                series: [BucketSeries(name: "使用率", color: StatsPalette.chart, series: .cpu)],
                yDomain: 0 ... 100,
                yTicks: [0, 25, 50, 75, 100],
                axisLabel: { "\(Int($0))%" },
                valueLabel: { String(format: "%.1f%%", $0) },
                details: bucketBreakdown
            )
        } else {
            HistoryChart(
                samples: points,
                range: span,
                series: [ChartSeries(name: "使用率", color: StatsPalette.chart) { $0.cpu }],
                yDomain: 0 ... 100,
                yTicks: [0, 25, 50, 75, 100],
                axisLabel: { "\(Int($0))%" },
                valueLabel: { String(format: "%.1f%%", $0) },
                details: breakdown
            )
        }
    }

    @ViewBuilder
    private func loadChart(_ points: [HistorySample]) -> some View {
        let cores = detail.reading?.cores
        let reference = cores.map { (Double($0), "コア数 \($0)") }
        if let long {
            let peak = long.buckets.compactMap { bucket in [HistorySeries.load1, .load5, .load15].compactMap { bucket[$0].map { Double($0.max) } }.max() }.max() ?? 0
            let scale = ChartScale.linear(maximum: max(peak, Double(cores ?? 1) * 1.1))
            BucketChart(
                buckets: long.chart,
                span: span,
                series: [
                    BucketSeries(name: "1分", color: StatsPalette.user, series: .load1),
                    BucketSeries(name: "5分", color: StatsPalette.wired, series: .load5),
                    BucketSeries(name: "15分", color: StatsPalette.swap, series: .load15),
                ],
                yDomain: 0 ... scale.upperBound,
                yTicks: scale.ticks,
                axisLabel: scale.label,
                valueLabel: { String(format: "%.2f", $0) },
                reference: reference,
                height: 150
            )
        } else {
            let peak = points.compactMap { [$0.load1, $0.load5, $0.load15].compactMap { $0 }.max() }.max() ?? 0
            let scale = ChartScale.linear(maximum: max(peak, Double(cores ?? 1) * 1.1))
            HistoryChart(
                samples: points,
                range: span,
                series: [
                    ChartSeries(name: "1分", color: StatsPalette.user) { $0.load1 },
                    ChartSeries(name: "5分", color: StatsPalette.wired) { $0.load5 },
                    ChartSeries(name: "15分", color: StatsPalette.swap) { $0.load15 },
                ],
                style: .lines,
                yDomain: 0 ... scale.upperBound,
                yTicks: scale.ticks,
                axisLabel: scale.label,
                valueLabel: { String(format: "%.2f", $0) },
                reference: reference,
                height: 150
            )
        }
    }

    private func dashboard(_ reading: HostReading) -> some View {
        HStack(alignment: .top, spacing: 28) {
            RingGauge(parts: Figures.cpuParts(reading), text: StatsFormat.ring(reading.cpuPercent / 100), lineWidth: 9)
                .frame(width: 110, height: 110)
                .padding(.top, 10)
                .help("CPU 使用率。赤がシステム、青がユーザー")
            VStack(spacing: 0) {
                StatsSectionTitle("詳細")
                FigureList(figures: Figures.cpuShares(reading, full: true) + Figures.cpuKinds(reading) + Figures.cpuCores(reading) + [
                    Figure(label: "起動してからの時間", value: Format.uptime(reading.uptimeSeconds)),
                ])
            }
            .frame(maxWidth: 300)
            VStack(spacing: 0) {
                StatsSectionTitle("平均負荷")
                FigureList(figures: Figures.load(reading))
            }
            .frame(maxWidth: 260)
        }
    }

    private func breakdown(_ sample: HistorySample) -> [(color: Color, text: String)] {
        var rows: [(color: Color, text: String)] = []
        if let system = sample.cpuSystem { rows.append((StatsPalette.system, String(format: "システム  %.1f%%", system))) }
        if let user = sample.cpuUser { rows.append((StatsPalette.user, String(format: "ユーザー  %.1f%%", user))) }
        if let ioWait = sample.cpuIOWait { rows.append((StatsPalette.ioWait, String(format: "I/O 待ち  %.1f%%", ioWait))) }
        return rows
    }

    /// The parts of a bucket's mean.
    private func bucketBreakdown(_ bucket: ChartBucket) -> [(color: Color, text: String)] {
        let parts: [(HistorySeries, Color, String)] = [(.cpuSystem, StatsPalette.system, "システム"), (.cpuUser, StatsPalette.user, "ユーザー"), (.cpuIOWait, StatsPalette.ioWait, "I/O 待ち")]
        return parts.compactMap { series, color, name in
            bucket[series].map { (color, String(format: "%@  平均 %.1f%%", name, Double($0.mean))) }
        }
    }
}

/// The busy share of each logical CPU in the last round, coloured by the
/// kind of core.
struct CoreBars: View {
    let usage: [Double]
    let kinds: [CoreKind]
    let date: Date?
    @State private var selection: String?

    var body: some View {
        PaneSection(
            title: "コアごとの使用率",
            note: date.map { "各論理コアの使用率（0〜100%）、\($0.formatted(StatsFormat.time)) のラウンド" } ?? "各論理コアの使用率（0〜100%）"
        ) {
            if usage.isEmpty {
                Text("このホストではコアごとの値を取得できません（ssh 越しの Mac は全体の値だけです）。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                if kinds.contains(where: { $0 != .other }) {
                    ChartLegend(items: legend)
                }
                chart
            }
        }
    }

    private var legend: [(color: Color, name: String)] {
        var seen: [CoreKind] = []
        for kind in kinds where !seen.contains(kind) {
            seen.append(kind)
        }
        return seen.map { (StatsPalette.core($0), $0.label) }
    }

    private func kind(_ index: Int) -> CoreKind {
        index < kinds.count ? kinds[index] : .other
    }

    private var chart: some View {
        Chart {
            ForEach(Array(usage.enumerated()), id: \.offset) { index, value in
                BarMark(x: .value("コア", "\(index)"), yStart: .value("下", 0), yEnd: .value("上", 100), width: .ratio(0.8))
                    .foregroundStyle(StatsPalette.columnTrack)
                BarMark(x: .value("コア", "\(index)"), yStart: .value("下", 0), yEnd: .value("使用率", value), width: .ratio(0.8))
                    .foregroundStyle(.linearGradient(
                        colors: [StatsPalette.core(kind(index)), StatsPalette.core(kind(index)).opacity(0.6)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            if let selection, let index = Int(selection), usage.indices.contains(index) {
                RuleMark(x: .value("コア", selection))
                    .foregroundStyle(Color.secondary.opacity(0.3))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        ChartReadout(
                            title: "コア \(index)" + (kind(index) == .other ? "" : "（\(kind(index).label)）"),
                            rows: [(StatsPalette.core(kind(index)), String(format: "%.1f%%", usage[index]))]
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
        .chartPlotStyle { plot in
            plot.background(StatsPalette.chartBox, in: RoundedRectangle(cornerRadius: 6))
        }
        .frame(height: 130)
    }
}

extension CoreKind {
    var label: String {
        switch self {
        case .efficiency: "高効率コア"
        case .performance: "高性能コア"
        case .super: "スーパーコア"
        case .other: "コア"
        }
    }

    /// As Stats writes the clusters ("4 efficiency • 8 performance").
    var shortLabel: String {
        switch self {
        case .efficiency: "高効率"
        case .performance: "高性能"
        case .super: "スーパー"
        case .other: "その他"
        }
    }
}

/// One process in a detail table.
struct ProcessRow {
    var pid: Int
    var name: String
    var user: String
    var cpu: Double
    var resident: Double
    var commandLine: String
    /// Resident memory change over the range, and whether it keeps rising.
    var change: Double?
    var rising: Bool

    var changeValue: Double { change ?? 0 }

    var usage: ProcessUsage {
        ProcessUsage(pid: pid, command: name, user: user, cpuPercent: cpu, residentBytes: resident, commandLine: commandLine)
    }
}

/// A sortable table of a host's busiest processes, with Stats' icons.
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
        PaneSection(title: title, note: source) {
            if let rows = rows, !rows.isEmpty {
                DetailTable(
                    rows: rows.sorted(using: sortOrder.isEmpty ? defaultOrder : sortOrder),
                    columns: order == .cpu ? cpuColumns : memoryColumns,
                    sortOrder: $sortOrder,
                    defaultOrder: defaultOrder
                )
            } else {
                Text("プロセスの一覧はまだありません。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cpuColumns: [DetailTable<ProcessRow>.Column] {
        [
            .init(title: "名前", comparator: KeyPathComparator(\.name)) { AnyView(nameCell($0)) },
            .init(title: "PID", width: 64, alignment: .trailing, comparator: KeyPathComparator(\.pid)) { AnyView(pidCell($0)) },
            .init(title: "ユーザー", width: 104, comparator: KeyPathComparator(\.user)) { AnyView(Text($0.user)) },
            .init(title: "%CPU", width: 60, alignment: .trailing, comparator: KeyPathComparator(\.cpu), firstOrder: .reverse) { AnyView(cpuCell($0)) },
            .init(title: "メモリ", width: 76, alignment: .trailing, comparator: KeyPathComparator(\.resident), firstOrder: .reverse) { AnyView(residentCell($0)) },
        ]
    }

    private var memoryColumns: [DetailTable<ProcessRow>.Column] {
        [
            .init(title: "名前", comparator: KeyPathComparator(\.name)) { AnyView(nameCell($0)) },
            .init(title: "PID", width: 64, alignment: .trailing, comparator: KeyPathComparator(\.pid)) { AnyView(pidCell($0)) },
            .init(title: "ユーザー", width: 104, comparator: KeyPathComparator(\.user)) { AnyView(Text($0.user)) },
            .init(title: "メモリ", width: 76, alignment: .trailing, comparator: KeyPathComparator(\.resident), firstOrder: .reverse) { AnyView(residentCell($0)) },
            .init(title: "期間中の変化", width: 92, alignment: .trailing, comparator: KeyPathComparator(\.changeValue), firstOrder: .reverse) { row in
                AnyView(
                    Text(row.change.map(Format.signedBytes) ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(row.rising ? Color(nsColor: .systemOrange) : .primary)
                )
            },
            .init(title: "%CPU", width: 60, alignment: .trailing, comparator: KeyPathComparator(\.cpu), firstOrder: .reverse) { AnyView(cpuCell($0)) },
        ]
    }

    private func pidCell(_ row: ProcessRow) -> some View {
        Text(String(row.pid)).monospacedDigit().foregroundStyle(.secondary)
    }

    private func nameCell(_ row: ProcessRow) -> some View {
        HStack(spacing: 5) {
            ProcessIcon(process: row.usage, isLocal: isLocal)
                .frame(width: 14, height: 14)
            Text(row.name)
                .truncationMode(.middle)
            if row.rising {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .help("常駐メモリが増え続けています（リークの疑い）")
            }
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
        let time = table.date.formatted(StatsFormat.time)
        if !table.allUsers {
            return "このユーザーのプロセスだけ（\(time)）。" + share
        }
        if isLocal {
            return "すべてのユーザーのプロセス（/bin/ps、5秒ごと、\(time) 時点）。" + share
        }
        return "すべてのユーザーのプロセス（ssh 越しの ps、\(time) 時点）。" + share
    }
}
