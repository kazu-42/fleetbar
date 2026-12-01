import Charts
import FleetBarCore
import SwiftUI

/// The memory pane: the pressure gauge, the usage ring and the parts, the
/// usage history, processes whose memory keeps growing, and the largest
/// processes.
struct MemorySection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    let range: HistoryRange
    let now: Date
    /// 24 hours or 7 days: the buckets, drawn instead of the rounds.
    var long: LongRangeHistory?

    var body: some View {
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 14) {
            if let reading = detail.reading {
                PaneBox { dashboard(reading) }
            }
            PaneSection(title: "使用率の履歴", note: "使用済みのメモリとスワップ。破線は物理メモリの大きさ" + (long.map { "。" + $0.legend } ?? "")) {
                usageChart(points)
            }
            if range.hasProcessSamples {
                let findings = LeakDetector.analyze(detail.history.processMemory(in: range, now: now), range: range.seconds)
                suspects(findings)
                ProcessTableView(
                    title: "上位プロセス",
                    table: detail.reading?.processTable,
                    order: .memory,
                    isLocal: detail.host.isLocal,
                    findings: findings
                )
            } else {
                LongRangeNote(title: "リークの疑いと上位プロセス", text: LongRangeHistory.processNote)
            }
        }
    }

    @ViewBuilder
    private func usageChart(_ points: [HistorySample]) -> some View {
        let total = detail.reading?.memoryTotalBytes
            ?? (long.map { $0.buckets.compactMap { $0[.memoryTotal].map { Double($0.max) } }.max() } ?? points.compactMap(\.memoryTotal).max())
            ?? 0
        let scale = ChartScale.bytes(maximum: total)
        let reference = total > 0 ? (total, "物理メモリ \(Format.shortBytes(total))") : nil
        if let long {
            BucketChart(
                buckets: long.chart,
                span: span,
                series: [
                    BucketSeries(name: "使用済み", color: StatsPalette.chart, series: .memoryUsed),
                    BucketSeries(name: "スワップ", color: StatsPalette.swap, series: .swapUsed),
                ],
                yDomain: 0 ... max(total, 1),
                yTicks: scale.ticks.filter { $0 <= total },
                axisLabel: scale.label,
                valueLabel: Format.bytes,
                reference: reference
            )
        } else {
            HistoryChart(
                samples: points,
                range: span,
                series: [
                    ChartSeries(name: "使用済み", color: StatsPalette.chart) { $0.memoryUsed },
                    ChartSeries(name: "スワップ", color: StatsPalette.swap) { $0.swapUsed },
                ],
                yDomain: 0 ... max(total, 1),
                yTicks: scale.ticks.filter { $0 <= total },
                axisLabel: scale.label,
                valueLabel: Format.bytes,
                reference: reference
            )
        }
    }

    private func dashboard(_ reading: HostReading) -> some View {
        HStack(alignment: .top, spacing: 28) {
            HStack(spacing: 18) {
                if let pressure = reading.memoryBreakdown?.pressure {
                    HalfGauge(active: pressure.segment, title: pressure.label)
                        .frame(width: 84, height: 66)
                        .help("macOS のメモリプレッシャー（kern.memorystatus_vm_pressure_level）")
                }
                RingGauge(parts: Figures.memoryParts(reading), text: StatsFormat.ring(reading.memoryFraction), lineWidth: 9)
                    .frame(width: 110, height: 110)
                    .help("物理メモリのうち使用中の割合")
            }
            .padding(.top, 10)
            VStack(spacing: 0) {
                StatsSectionTitle("詳細")
                StatsRow(label: "使用済み", value: Format.gibibytes(used: reading.memoryUsedBytes, total: reading.memoryTotalBytes))
                SegmentBar(parts: Figures.memoryParts(reading))
                    .padding(.bottom, 4)
                FigureList(figures: Figures.memoryParts(detail: reading))
                StatsRow(label: "スワップ", value: "\(Format.bytes(reading.swapUsedBytes)) / \(Format.bytes(reading.swapTotalBytes))")
            }
            .frame(maxWidth: 340)
        }
    }

    private func suspects(_ findings: [ProcessKey: LeakFinding]) -> some View {
        let rising = findings.values.filter(\.rising).sorted { $0.change > $1.change }
        return PaneSection(
            title: "リークの疑い",
            note: "この期間に常駐メモリが増え続けたプロセス。短いスパイクや再起動（PID が変わる）は数えません"
        ) {
            if rising.isEmpty {
                Label("増え続けているプロセスはありません", systemImage: "checkmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(rising, id: \.key) { finding in
                        StatsRow(
                            color: Color(nsColor: .systemOrange),
                            label: "\(finding.key.command)（PID \(String(finding.key.pid))）",
                            value: "\(Format.shortBytes(finding.first)) → \(Format.shortBytes(finding.last))（\(Format.signedBytes(finding.change))）"
                        )
                    }
                }
            }
        }
    }
}
