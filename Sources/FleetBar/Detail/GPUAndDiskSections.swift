import Charts
import FleetBarCore
import SwiftUI

/// The GPU pane: per GPU its utilisation ring and figures, then the
/// utilisation and memory histories (Stats 3.1: no renderer or tiler).
struct GPUSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>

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
                PaneSection(title: "使用率の履歴", note: "詳細ウィンドウかポップオーバーを開いている間だけ計測します（0〜100%）") {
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
                if points.contains(where: { $0.gpuMemory != nil }) {
                    PaneSection(title: "メモリの履歴", note: gpus.first?.vendor == .apple ? "Apple silicon は統合メモリのうち GPU が使っている量" : "GPU のメモリのうち使用中の量") {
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

/// The disk pane: each volume as Stats draws it, its ring, figures and
/// usage bar.
struct DiskSection: View {
    let detail: HostDetail

    var body: some View {
        let disks = detail.reading?.disks ?? []
        VStack(alignment: .leading, spacing: 14) {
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
