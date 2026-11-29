import FleetBarCore
import SwiftUI

/// One host in the popover: its name and state, then its modules as in
/// Stats' combined popup. A click anywhere opens the host's detail window.
struct HostColumnView: View {
    let card: HostCard
    /// Opens the detail window, at a module or where it was.
    var open: (StatsModule?) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let reading = card.reading {
                CPUPortal(reading: reading, history: card.cpuHistory) { open(.cpu) }
                if !reading.topProcesses.isEmpty {
                    ProcessesPortal(processes: reading.topProcesses, isLocal: card.host.isLocal)
                }
                if let gpu = reading.gpus.first {
                    GPUPortal(gpu: gpu) { open(.gpu) }
                }
                MemoryPortal(reading: reading) { open(.memory) }
                if let disk = reading.disks.first {
                    DiskPortal(disk: disk, io: reading.diskIO, history: card.diskHistory) { open(.disk) }
                }
                NetworkPortal(reading: reading, history: card.networkHistory, answered: card.answered, isLocal: card.host.isLocal) { open(.network) }
                if let battery = reading.battery {
                    BatteryPortal(battery: battery) { open(.battery) }
                }
            } else {
                Text(card.consecutiveFailures > 0 ? "接続できません" : "取得中…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
            if card.consecutiveFailures > 0 {
                failureNote
            }
        }
        .padding(.horizontal, StatsMetrics.margin)
        .padding(.vertical, 6)
        .frame(width: StatsMetrics.popupWidth, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture { open(nil) }
    }

    private var header: some View {
        HStack(spacing: 6) {
            StatusDot(failures: card.consecutiveFailures, answered: card.reading != nil)
            Text(card.host.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .help(card.reading.map { "\($0.hostname) · \($0.release) · 起動してから \(Format.uptime($0.uptimeSeconds))" } ?? card.host.name)
            Spacer(minLength: 4)
            if let date = card.reading?.date {
                Text(date, format: StatsFormat.time)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .help("最後のラウンド")
            }
            Button {
                open(nil)
            } label: {
                Text("詳細")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help("「\(card.host.name)」の詳細ウィンドウを開きます（列のクリックや右クリックでも開きます）")
        }
        .frame(height: 24)
    }

    private var failureNote: some View {
        var text = "応答なし（\(card.consecutiveFailures)回連続）"
        if let attempt = card.lastAttempt {
            text += " · 最終試行 \(attempt.formatted(StatsFormat.time))"
        }
        return Text(text)
            .font(.system(size: 11))
            .foregroundStyle(card.consecutiveFailures >= MenuBarIcon.warningThreshold ? StatsPalette.down : Color(nsColor: .systemOrange))
            .fixedSize(horizontal: false, vertical: true)
    }
}
