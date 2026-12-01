import Charts
import FleetBarCore
import SwiftUI

/// The GPU pane: per GPU its utilisation ring and figures, then the
/// utilisation and memory histories (Stats 3.1: no renderer or tiler).
struct GPUSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    /// 24 hours or 7 days: the buckets, drawn instead of the rounds.
    var long: LongRangeHistory?

    var body: some View {
        let gpus = detail.reading?.gpus ?? []
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 14) {
            if gpus.isEmpty {
                ContentUnavailableView {
                    Label("GPU のデータはありません", systemImage: StatsModule.gpu.symbol)
                } description: {
                    Text(noDataReason)
                }
            } else {
                ForEach(gpus) { gpu in
                    PaneBox { GPUDashboard(gpu: gpu) }
                }
                PaneSection(title: "使用率の履歴", note: "詳細ウィンドウかポップオーバーを開いている間だけ計測します（0〜100%）" + (long.map { "。" + $0.legend } ?? "")) {
                    if let long {
                        BucketChart(
                            buckets: long.chart,
                            span: span,
                            series: [BucketSeries(name: "使用率", color: StatsPalette.chart, series: .gpu)],
                            yDomain: 0 ... 100,
                            yTicks: [0, 25, 50, 75, 100],
                            axisLabel: { "\(Int($0))%" },
                            valueLabel: { String(format: "%.0f%%", $0) }
                        )
                    } else {
                        HistoryChart(
                            samples: points,
                            range: span,
                            series: [ChartSeries(name: "使用率", color: StatsPalette.chart) { $0.gpu }],
                            yDomain: 0 ... 100,
                            yTicks: [0, 25, 50, 75, 100],
                            axisLabel: { "\(Int($0))%" },
                            valueLabel: { String(format: "%.0f%%", $0) }
                        )
                    }
                }
                if let long {
                    let peak = long.buckets.compactMap { $0[.gpuMemory].map { Double($0.max) } }.max()
                    if let peak {
                        let scale = ChartScale.bytes(maximum: peak)
                        PaneSection(title: "メモリの履歴", note: memoryNote + "。" + long.legend) {
                            BucketChart(
                                buckets: long.chart,
                                span: span,
                                series: [BucketSeries(name: "使用中", color: StatsPalette.compressed, series: .gpuMemory)],
                                yDomain: 0 ... scale.upperBound,
                                yTicks: scale.ticks,
                                axisLabel: scale.label,
                                valueLabel: Format.bytes,
                                height: 140
                            )
                        }
                    }
                } else if points.contains(where: { $0.gpuMemory != nil }) {
                    PaneSection(title: "メモリの履歴", note: memoryNote) {
                        let peak = points.compactMap(\.gpuMemory).max() ?? 0
                        let scale = ChartScale.bytes(maximum: peak)
                        HistoryChart(
                            samples: points,
                            range: span,
                            series: [ChartSeries(name: "使用中", color: StatsPalette.compressed) { $0.gpuMemory }],
                            yDomain: 0 ... scale.upperBound,
                            yTicks: scale.ticks,
                            axisLabel: scale.label,
                            valueLabel: Format.bytes,
                            height: 140
                        )
                    }
                }
            }
        }
    }

    private var memoryNote: String {
        detail.reading?.gpus.first?.vendor == .apple ? "Apple silicon は統合メモリのうち GPU が使っている量" : "GPU のメモリのうち使用中の量"
    }

    private var noDataReason: String {
        if detail.host.isLocal {
            return "IOKit の IOAccelerator から読めませんでした。"
        }
        if detail.reading?.kernel == "Darwin" {
            return "ssh 越しの ioreg から GPU の統計を読めませんでした。"
        }
        return "Linux では NVIDIA の GPU（nvidia-smi）だけを読みます。このホストにはありません。"
    }
}

/// One GPU: its utilisation ring and its figures.
struct GPUDashboard: View {
    let gpu: GPUReading

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            RingGauge(parts: [.init(value: (gpu.deviceUtilization ?? 0) / 100, color: StatsPalette.chart)], lineWidth: 9)
                .frame(width: 110, height: 110)
                .padding(.top, 10)
                .help("GPU 全体の使用率（Device Utilization）")
            VStack(spacing: 0) {
                StatsSectionTitle("詳細")
                FigureList(figures: Figures.gpu(gpu))
            }
            .frame(maxWidth: 340)
        }
    }
}

/// The disk pane: the disks' activity now and over the range, then each
/// volume as Stats draws it, its ring, figures and usage bar.
struct DiskSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>
    /// 24 hours or 7 days: the buckets, drawn instead of the rounds.
    var long: LongRangeHistory?

    var body: some View {
        let disks = detail.reading?.disks ?? []
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 14) {
            if let io = detail.reading?.diskIO {
                PaneBox {
                    HStack(alignment: .top, spacing: 28) {
                        NetworkDashboard.rate(Int(io.readBytesPerSecond.rounded()), name: "読み込み", color: StatsPalette.read)
                        NetworkDashboard.rate(Int(io.writeBytesPerSecond.rounded()), name: "書き込み", color: StatsPalette.write)
                        VStack(spacing: 0) {
                            FigureList(figures: Figures.diskTotals(io))
                        }
                        .frame(maxWidth: 300)
                    }
                    .frame(height: 70)
                }
            }
            let note = "すべてのディスクの合計。上が書き込み、下が読み込みで、それぞれの最大に合わせた目盛りです。ポップオーバーか詳細ウィンドウを開いている間だけ計測します"
            if let long {
                if long.buckets.contains(where: { $0[.diskRead] != nil || $0[.diskWrite] != nil }) {
                    PaneSection(title: "読み書きの履歴", note: note + "。" + long.legend) {
                        BucketMirroredChart(
                            buckets: long.chart,
                            span: span,
                            upper: ("書き込み", StatsPalette.write, .diskWrite),
                            lower: ("読み込み", StatsPalette.read, .diskRead)
                        )
                    }
                }
            } else if points.contains(where: { $0.diskRead != nil || $0.diskWrite != nil }) {
                PaneSection(title: "読み書きの履歴", note: note) {
                    MirroredRateChart(
                        samples: points,
                        range: span,
                        upper: ("書き込み", StatsPalette.write, { $0.diskWrite }),
                        lower: ("読み込み", StatsPalette.read, { $0.diskRead })
                    )
                }
            }
            if let processes = detail.reading?.processIO, !processes.isEmpty || DiskSection.readsProcessIO(detail) {
                if long == nil {
                    ProcessIOTable(processes: processes)
                } else {
                    LongRangeNote(title: "プロセスごとの読み書き（自分のプロセス）", text: LongRangeHistory.processNote)
                }
            }
            PaneSection(title: "ボリューム", note: "擬似ファイルシステムと macOS のシステムボリュームは除外") {
                if disks.isEmpty {
                    Text("ボリュームの値はまだありません。").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                ForEach(Array(disks.enumerated()), id: \.element.id) { index, disk in
                    if index > 0 {
                        Divider()
                    }
                    VolumeView(disk: disk)
                }
            }
        }
    }
}

extension DiskSection {
    /// This Mac and the servers read by an agent count each of this user's
    /// processes' disk traffic; MachineStatus's commands do not.
    static func readsProcessIO(_ detail: HostDetail) -> Bool {
        detail.host.isLocal || detail.agentStatus?.isInUse == true
    }
}

/// This user's busiest processes by disk traffic over the last round.
struct ProcessIOTable: View {
    let processes: [ProcessIOUsage]
    @State private var sortOrder: [KeyPathComparator<ProcessIOUsage>] = []

    private static let defaultOrder = [KeyPathComparator(\ProcessIOUsage.total, order: .reverse)]

    var body: some View {
        PaneSection(title: "プロセスごとの読み書き（自分のプロセス）", note: "直近のラウンドでディスクを読み書きした、このユーザーのプロセス。ほかのユーザーのものは root なしでは読めません") {
            if processes.isEmpty {
                Text("直近のラウンドでディスクを読み書きした自分のプロセスはありません。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                DetailTable(
                    rows: processes.sorted(using: sortOrder.isEmpty ? Self.defaultOrder : sortOrder),
                    columns: [
                        .init(title: "プロセス", comparator: KeyPathComparator(\ProcessIOUsage.command)) { AnyView(Text($0.command).lineLimit(1).truncationMode(.middle)) },
                        .init(title: "PID", width: 70, alignment: .trailing, comparator: KeyPathComparator(\ProcessIOUsage.pid)) { AnyView(Text(String($0.pid)).monospacedDigit().foregroundStyle(.secondary)) },
                        .init(title: "読み込み", width: 96, alignment: .trailing, comparator: KeyPathComparator(\ProcessIOUsage.readBytesPerSecond), firstOrder: .reverse) {
                            AnyView(Text(Format.rate(Int($0.readBytesPerSecond.rounded()))).monospacedDigit())
                        },
                        .init(title: "書き込み", width: 96, alignment: .trailing, comparator: KeyPathComparator(\ProcessIOUsage.writeBytesPerSecond), firstOrder: .reverse) {
                            AnyView(Text(Format.rate(Int($0.writeBytesPerSecond.rounded()))).monospacedDigit())
                        },
                    ],
                    sortOrder: $sortOrder,
                    defaultOrder: Self.defaultOrder
                )
            }
        }
    }
}

extension ProcessIOUsage {
    /// Bytes read and written per second.
    var total: Double { readBytesPerSecond + writeBytesPerSecond }
}

/// The sensors pane: each temperature an agent reads, by chip.
struct SensorsSection: View {
    let detail: HostDetail

    var body: some View {
        let sensors = detail.reading?.temperatures ?? []
        VStack(alignment: .leading, spacing: 14) {
            if sensors.isEmpty {
                ContentUnavailableView("温度センサーはありません", systemImage: StatsModule.sensors.symbol)
            } else {
                PaneSection(title: "温度", note: "Linux の hwmon（/sys/class/hwmon）から、root なしで読めるもの。詳細ウィンドウを開いている間だけ読みます") {
                    DetailTable(
                        rows: Array(sensors.enumerated()),
                        columns: [
                            .init(title: "チップ", width: 140) { AnyView(Text($0.element.chip).foregroundStyle(.secondary)) },
                            .init(title: "センサー") { AnyView(Text($0.element.label)) },
                            .init(title: "温度", width: 90, alignment: .trailing) { AnyView(Text(Self.celsius($0.element.celsius)).monospacedDigit()) },
                        ],
                        sortOrder: .constant([])
                    )
                    .frame(maxWidth: 520)
                }
            }
        }
    }

    static func celsius(_ value: Double) -> String {
        String(format: "%.1f °C", value)
    }
}

/// One volume: Stats' disk box with the name, the usage bar and the free
/// space, next to its ring and figures.
struct VolumeView: View {
    let disk: DiskUsage

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            RingGauge(parts: Figures.diskParts(disk), text: StatsFormat.ring(disk.percent / 100), lineWidth: 7)
                .frame(width: 70, height: 70)
            VStack(alignment: .leading, spacing: 4) {
                Text(disk.mountPoint)
                    .font(.system(size: 13, weight: .medium))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                SegmentBar(parts: Figures.diskParts(disk), height: 6)
                HStack {
                    Text("\(Format.bytes(disk.freeBytes)) 空き / \(Format.bytes(disk.sizeBytes))")
                    Spacer()
                    Text(Format.percent(disk.percent))
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .frame(maxWidth: 360)
            VStack(spacing: 0) {
                FigureList(figures: Figures.disk(disk, named: false))
            }
            .frame(maxWidth: 260)
        }
        .padding(.vertical, 2)
    }
}

/// The battery pane: the level as Stats draws it, then the details.
struct BatterySection: View {
    let detail: HostDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let battery = detail.reading?.battery {
                PaneBox {
                    HStack(alignment: .center, spacing: 28) {
                        BatteryGlyph(level: battery.level, charging: battery.isCharging, onPower: battery.onAC)
                            .frame(width: 120, height: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(StatsFormat.ring(battery.level))
                                .font(.system(size: 30, weight: .light))
                                .monospacedDigit()
                            Text(Figures.batteryState(battery))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                PaneSection(title: "詳細", note: "IOPowerSources と AppleSmartBattery から。ポップオーバーか詳細ウィンドウを開いている間だけ読みます") {
                    FigureList(figures: Figures.battery(battery))
                        .frame(maxWidth: 360)
                }
            } else {
                ContentUnavailableView("バッテリーはありません", systemImage: StatsModule.battery.symbol)
            }
        }
    }
}
