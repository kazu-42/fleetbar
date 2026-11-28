import FleetBarCore
import SwiftUI

struct HostCardView: View {
    let card: HostCard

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
            GridRow {
                label("CPU")
                HStack(spacing: 6) {
                    UsageBar(fraction: reading.cpuPercent / 100)
                    Text(Format.percent(reading.cpuPercent))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                    Sparkline(values: card.cpuHistory, capacity: HostWorker.historyLength)
                        .frame(width: 96, height: 16)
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
            GridRow {
                label("ネットワーク")
                if let receive = reading.receiveBytesPerSecond, let transmit = reading.transmitBytesPerSecond {
                    Text("↓ \(Format.rate(receive))   ↑ \(Format.rate(transmit))")
                        .monospacedDigit()
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if !reading.topProcesses.isEmpty {
                GridRow {
                    label("プロセス")
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(reading.topProcesses) { process in
                            HStack(spacing: 6) {
                                Text(process.command)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(String(format: "%.1f%%", process.cpuPercent))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .font(.callout)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
    }

    static func shortHostname(_ hostname: String) -> String {
        hostname.split(separator: ".", maxSplits: 1).first.map(String.init) ?? hostname
    }

    private static let timeFormat = Date.FormatStyle()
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

/// CPU history as a line, 0-100%, newest at the right edge. Slots are
/// fixed, so the line grows from the right as rounds come in.
struct Sparkline: View {
    var values: [Double]
    var capacity: Int

    var body: some View {
        SparklineShape(values: values, capacity: capacity)
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            .background(alignment: .bottom) {
                Rectangle()
                    .fill(.quaternary)
                    .frame(height: 1)
            }
    }
}

struct SparklineShape: Shape {
    var values: [Double]
    var capacity: Int

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, capacity > 1 else { return path }
        let step = rect.width / CGFloat(capacity - 1)
        let shown = values.suffix(capacity)
        for (offset, value) in shown.enumerated() {
            let x = rect.maxX - CGFloat(shown.count - 1 - offset) * step
            let y = rect.maxY - CGFloat(min(100, max(0, value)) / 100) * rect.height
            if offset == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}
