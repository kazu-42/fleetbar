import FleetBarCore
import SwiftUI

struct HostCardView: View {
    let card: HostCard
    /// Opens this host's detail window.
    var openDetail: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let reading = card.reading {
                // A cloud VM's FQDN would push the release out of the line;
                // the full name is in the tooltip.
                Text("\(Self.shortHostname(reading.hostname)) · \(reading.release) · 稼働 \(Format.uptime(reading.uptimeSeconds))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(reading.hostname)
                metrics(reading)
                if !reading.topProcesses.isEmpty {
                    processes(reading.topProcesses)
                }
            } else {
                Text(card.consecutiveFailures > 0 ? "接続できません" : "取得中…")
                    .foregroundStyle(.secondary)
            }
            if card.consecutiveFailures > 0 {
                failureNote
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture(perform: openDetail)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(card.host.name)
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let date = card.reading?.date {
                Text("更新 \(date, format: Self.timeFormat)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Button(action: openDetail) {
                Label("詳細", systemImage: "chevron.right.circle")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("「\(card.host.name)」の詳細ウィンドウを開きます（カードのクリックでも開きます）")
        }
    }

    private var statusColor: Color {
        switch card.consecutiveFailures {
        case 0: card.reading == nil ? .gray : .green
        case 1: .orange
        default: .red
        }
    }

    private var failureNote: some View {
        var text = "応答なし（\(card.consecutiveFailures)回連続）"
        if let attempt = card.lastAttempt {
            text += " · 最終試行 \(attempt.formatted(Self.timeFormat))"
        }
        return Text(text)
            .font(.caption)
            .foregroundStyle(card.consecutiveFailures >= MenuBarIcon.warningThreshold ? .red : .orange)
    }

    private func metrics(_ reading: HostReading) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 5) {
            GridRow(alignment: .center) {
                label("CPU")
                HStack(spacing: 6) {
                    UsageBar(fraction: reading.cpuPercent / 100)
                    Text(Format.percent(reading.cpuPercent))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                    ScaledSparkline(
                        series: [.init(values: card.cpuHistory, color: .accentColor)],
                        upperBound: 100,
                        topLabel: "100%",
                        capacity: HostWorker.historyLength
                    )
                    .frame(width: 112, height: 26)
                    .help("直近\(HostWorker.historyLength)回のCPU使用率（0〜100%）")
                }
            }
            GridRow {
                label("負荷")
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(Format.load(reading.load1))  \(Format.load(reading.load5))  \(Format.load(reading.load15))")
                        .monospacedDigit()
                    if let perCore = reading.loadPerCore, let cores = reading.cores {
                        Text("コアあたり \(Format.load(perCore))（\(cores)コア）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            GridRow {
                label("メモリ")
                HStack(spacing: 6) {
                    UsageBar(fraction: reading.memoryFraction)
                    Text(Format.gibibytes(used: reading.memoryUsedBytes, total: reading.memoryTotalBytes))
                        .monospacedDigit()
                }
            }
            // Hidden until it would read at least 0.1 GiB.
            if reading.swapUsedBytes >= 0.05 * 1_073_741_824 {
                GridRow {
                    label("スワップ")
                    Text(Format.gibibytes(used: reading.swapUsedBytes, total: reading.swapTotalBytes))
                        .monospacedDigit()
                }
            }
            ForEach(reading.disks.prefix(2)) { disk in
                GridRow {
                    label("ディスク")
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            UsageBar(fraction: disk.percent / 100)
                            Text("\(disk.used) / \(disk.size)（\(Format.percent(disk.percent))）")
                                .monospacedDigit()
                        }
                        Text(disk.mountPoint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            GridRow(alignment: .center) {
                label("ネットワーク")
                network(reading)
            }
        }
        .font(.callout)
    }

    private func network(_ reading: HostReading) -> some View {
        let scale = ChartScale.rate(maximum: card.networkHistory.map { max($0.receive, $0.transmit) }.max() ?? 0)
        return HStack(spacing: 6) {
            if let receive = reading.receiveBytesPerSecond, let transmit = reading.transmitBytesPerSecond {
                VStack(alignment: .leading, spacing: 1) {
                    Text("↓ \(Format.rate(receive))")
                        .foregroundStyle(Self.receiveColor)
                    Text("↑ \(Format.rate(transmit))")
                        .foregroundStyle(Self.transmitColor)
                }
                .monospacedDigit()
                .frame(width: 96, alignment: .leading)
            } else {
                Text("—").foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)
            }
            ScaledSparkline(
                series: [
                    .init(values: card.networkHistory.map(\.receive), color: Self.receiveColor),
                    .init(values: card.networkHistory.map(\.transmit), color: Self.transmitColor),
                ],
                upperBound: scale.upperBound,
                topLabel: scale.upperLabel,
                capacity: HostWorker.historyLength
            )
            .frame(width: 112, height: 26)
            .help("直近\(HostWorker.historyLength)回の受信（青）と送信（橙）。上端は \(scale.upperLabel)")
        }
    }

    private func processes(_ processes: [ProcessUsage]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(card.host.isLocal ? "CPU 上位（自分のプロセス）" : "CPU 上位")
                    .help(card.host.isLocal
                        ? "This Mac のここでの一覧は、このユーザーのプロセスだけです（macOS はほかのユーザーのプロセスを見せません）。WindowServer などを含む全プロセスは詳細ウィンドウにあります。"
                        : "CPU 使用率の高いプロセス")
                Spacer(minLength: 4)
                Text("CPU")
                    .frame(width: 52, alignment: .trailing)
                    .help("1コアを使い切ると100%。複数のコアを使うプロセスは100%を超えます。")
                Text("メモリ")
                    .frame(width: 64, alignment: .trailing)
                    .help("常駐メモリ（RSS）")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(processes) { process in
                HStack(spacing: 6) {
                    Text(process.command)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(process.commandLine ?? process.command)
                    Spacer(minLength: 4)
                    Text(String(format: "%.1f%%", process.cpuPercent))
                        .frame(width: 52, alignment: .trailing)
                    Text(process.residentBytes.map(Format.shortBytes) ?? "—")
                        .frame(width: 64, alignment: .trailing)
                }
                .font(.callout)
                .monospacedDigit()
            }
        }
        .padding(.top, 2)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
    }

    static let receiveColor = Color.blue
    static let transmitColor = Color.orange

    static func shortHostname(_ hostname: String) -> String {
        hostname.split(separator: ".", maxSplits: 1).first.map(String.init) ?? hostname
    }

    static let timeFormat = Date.FormatStyle()
        .hour(.twoDigits(amPM: .omitted))
        .minute(.twoDigits)
        .second(.twoDigits)
}

/// A fixed-width usage bar; amber from 70%, red from 90%.
struct UsageBar: View {
    var fraction: Double
    var width: CGFloat = 90

    var body: some View {
        let clamped = min(1, max(0, fraction.isFinite ? fraction : 0))
        Capsule()
            .fill(.quaternary)
            .frame(width: width, height: 6)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(color(clamped))
                    .frame(width: clamped > 0 ? max(4, width * clamped) : 0, height: 6)
            }
    }

    private func color(_ value: Double) -> Color {
        if value >= 0.9 { return .red }
        if value >= 0.7 { return .orange }
        return .accentColor
    }
}

/// A small history chart on a fixed scale from 0 to `upperBound`, with a
/// faint guide and the bound's label at the top and 0 at the bottom, so
/// its range is never a guess. Slots are fixed: the lines grow from the
/// right as rounds come in.
struct ScaledSparkline: View {
    struct Series {
        var values: [Double]
        var color: Color
    }

    var series: [Series]
    var upperBound: Double
    var topLabel: String
    var capacity: Int

    var body: some View {
        HStack(alignment: .top, spacing: 3) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(topLabel)
                Spacer(minLength: 0)
                Text("0")
            }
            .font(.system(size: 8))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
            .fixedSize(horizontal: true, vertical: false)
            ZStack {
                // The upper bound.
                SparklineGuide()
                    .stroke(.tertiary, style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                Rectangle()
                    .fill(.quaternary)
                    .frame(height: 1)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                ForEach(series.indices, id: \.self) { index in
                    SparklineShape(values: series[index].values, capacity: capacity, upperBound: upperBound)
                        .stroke(series[index].color, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct SparklineGuide: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

struct SparklineShape: Shape {
    var values: [Double]
    var capacity: Int
    var upperBound: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, capacity > 1, upperBound > 0 else { return path }
        let step = rect.width / CGFloat(capacity - 1)
        let shown = values.suffix(capacity)
        for (offset, value) in shown.enumerated() {
            let x = rect.maxX - CGFloat(shown.count - 1 - offset) * step
            let y = rect.maxY - CGFloat(min(upperBound, max(0, value)) / upperBound) * rect.height
            if offset == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}
