import Charts
import FleetBarCore
import SwiftUI

struct GPUSection: View {
    let detail: HostDetail
    let samples: [HistorySample]
    let span: ClosedRange<Date>

    var body: some View {
        let gpus = detail.reading?.gpus ?? []
        let points = HistorySample.downsample(samples, maxPoints: chartPointLimit)
        VStack(alignment: .leading, spacing: 22) {
            if gpus.isEmpty {
                ContentUnavailableView {
                    Label("GPU のデータはありません", systemImage: "cpu")
                } description: {
                    Text(noDataReason)
                }
            } else {
                ForEach(gpus) { gpu in
                    GPUCard(gpu: gpu)
                }
                VStack(alignment: .leading, spacing: 6) {
                    DetailHeading(title: "GPU 使用率の推移", subtitle: "詳細ウィンドウを表示している間だけ計測します（0〜100%）")
                    HistoryChart(
                        samples: points,
                        range: span,
                        series: [ChartSeries(name: "デバイス", color: .pink) { $0.gpu }],
                        yDomain: 0 ... 100,
                        yTicks: [0, 25, 50, 75, 100],
                        axisLabel: { "\(Int($0))%" },
                        valueLabel: { String(format: "%.0f%%", $0) }
                    )
                }
                if points.contains(where: { $0.gpuMemory != nil }) {
                    VStack(alignment: .leading, spacing: 6) {
                        let peak = points.compactMap(\.gpuMemory).max() ?? 0
                        let scale = ChartScale.bytes(maximum: peak)
                        DetailHeading(title: "GPU が使用中のメモリ", subtitle: "Apple silicon は統合メモリのうち GPU が使っている量")
                        HistoryChart(
                            samples: points,
                            range: span,
                            series: [ChartSeries(name: "使用中", color: .purple) { $0.gpuMemory }],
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

private struct GPUCard: View {
    let gpu: GPUReading

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(gpu.name).font(.headline)
                if let cores = gpu.coreCount {
                    Text("\(cores) コア").foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                if let value = gpu.deviceUtilization {
                    meter("デバイス", value, help: "GPU 全体の使用率（Device Utilization）")
                }
                if let value = gpu.rendererUtilization {
                    meter("レンダラ", value, help: "描画（Renderer Utilization）")
                }
                if let value = gpu.tilerUtilization {
                    meter("タイラ", value, help: "ジオメトリ処理（Tiler Utilization）")
                }
                if let used = gpu.memoryUsedBytes {
                    GridRow {
                        Text("メモリ").foregroundStyle(.secondary)
                        Text(memoryText(used: used))
                            .monospacedDigit()
                            .gridCellColumns(2)
                    }
                }
            }
            .font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func memoryText(used: Double) -> String {
        guard let limit = gpu.memoryLimitBytes else { return "使用中 \(Format.bytes(used))" }
        switch gpu.vendor {
        case .apple: return "使用中 \(Format.bytes(used)) / 割り当て済み \(Format.bytes(limit))"
        case .nvidia: return "\(Format.bytes(used)) / \(Format.bytes(limit))"
        }
    }

    private func meter(_ label: String, _ value: Double, help: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            UsageBar(fraction: value / 100, width: 200)
            Text(String(format: "%.0f%%", value)).monospacedDigit()
        }
        .help(help)
    }
}

struct DiskSection: View {
    let detail: HostDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailHeading(title: "ボリューム", subtitle: "擬似ファイルシステムと macOS のシステムボリュームは除外")
            let disks = detail.reading?.disks ?? []
            if disks.isEmpty {
                Text("ボリュームの値はまだありません。").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(disks) { disk in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(disk.mountPoint)
                            .font(.callout.weight(.medium))
                            .textSelection(.enabled)
                        Spacer()
                        Text(Format.percent(disk.percent))
                            .monospacedDigit()
                            .foregroundStyle(disk.percent >= 90 ? .red : (disk.percent >= 70 ? .orange : .primary))
                    }
                    UsageBar(fraction: disk.percent / 100, width: 420)
                    Text("使用 \(Format.bytes(disk.usedBytes)) / 容量 \(Format.bytes(disk.sizeBytes)) · 空き \(Format.bytes(disk.freeBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
