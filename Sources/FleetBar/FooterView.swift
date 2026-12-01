import AppKit
import FleetBarCore
import SwiftUI

struct FooterView: View {
    let model: MonitorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("更新間隔")
                    .foregroundStyle(.secondary)
                Picker("開いている時", selection: Binding(get: { model.openInterval }, set: { model.setOpenInterval($0) })) {
                    ForEach(RefreshPolicy.openChoices, id: \.self) { seconds in
                        Text(Format.interval(seconds)).tag(seconds)
                    }
                }
                .fixedSize()
                Picker("閉じている時", selection: Binding(get: { model.closedInterval }, set: { model.setClosedInterval($0) })) {
                    ForEach(RefreshPolicy.closedChoices, id: \.self) { seconds in
                        Text(Format.interval(seconds)).tag(seconds)
                    }
                }
                .fixedSize()
            }
            if model.lowPowerMode {
                Text("低電力モードのため更新間隔を2倍にしています")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            AgentSettings(model: model)
            HStack(spacing: 8) {
                Menu("ホストを追加") {
                    if model.canAddThisMac {
                        Button("This Mac（このMac）") {
                            model.addThisMac()
                        }
                        Divider()
                    }
                    let aliases = model.addableAliases
                    if aliases.isEmpty {
                        Text("~/.ssh/config に追加できる Host がありません")
                    }
                    ForEach(aliases, id: \.self) { alias in
                        Button(alias) {
                            model.addHost(alias: alias)
                        }
                    }
                }
                .fixedSize()
                Button("設定ファイルを開く") {
                    model.openHostsFile()
                }
                Spacer()
            }
            HStack {
                Toggle("ログイン時に起動", isOn: Binding(get: { model.launchAtLoginEnabled }, set: { model.setLaunchAtLogin($0) }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("終了") {
                    NSApplication.shared.terminate(nil)
                }
            }
            if model.launchAtLoginNeedsApproval {
                HStack(spacing: 6) {
                    Text("システム設定のログイン項目で FleetBar を許可してください。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("開く") {
                        model.openLoginItemsSettings()
                    }
                }
            }
            if let message = model.launchAtLoginMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.small)
    }
}

/// The servers' agent: the switch, and where each server's agent stands.
struct AgentSettings: View {
    let model: MonitorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("サーバーでエージェントを使う", isOn: Binding(get: { model.agentsEnabled }, set: { model.setAgentsEnabled($0) }))
                .toggleStyle(.checkbox)
                .help("各サーバーの ssh 接続の上で FleetBar のエージェント（~/.local/bin/fleetbar-agent）を動かし、ラウンドごとにコマンドを起動せずに読みます。無いか古ければ自動で入れ、使えない時は MachineStatus のコマンドで読みます。")
            ForEach(model.cards.filter { !$0.host.isLocal }) { card in
                HStack(spacing: 6) {
                    Text(card.host.name)
                        .foregroundStyle(.secondary)
                    Text(card.agentStatus.map(AgentPath.settingsLine) ?? "—")
                        .foregroundStyle(card.agentStatus.map(AgentPath.isProblem) == true ? Color(nsColor: .systemOrange) : .primary)
                }
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(card.agentStatus.map(AgentPath.help) ?? "")
            }
            Toggle("サーバーのエージェントにも fleetbar を使わせる", isOn: Binding(get: { model.fleetSharing }, set: { model.setFleetSharing($0) }))
                .toggleStyle(.checkbox)
                .disabled(!model.agentsEnabled)
                .help("ラウンドごとに全ホストの読み取り（配置の判断に要る値だけ。プロセス一覧と IP アドレスは送りません）を各サーバーのエージェントに渡し、サーバーの ~/.local/bin/fleetbar とスキル（~/.agents/skills と ~/.claude/skills の fleetbar）をチェックサムを確かめて置きます。サーバー上のエージェント（Codex、Claude）が fleetbar でどこに作業を回すか決められます。新しいポートは開きません。")
            if model.fleetSharing, model.agentsEnabled {
                ForEach(model.cards.filter { !$0.host.isLocal }) { card in
                    HStack(spacing: 6) {
                        Text(card.host.name)
                            .foregroundStyle(.secondary)
                        Text(card.companions?.summary ?? (card.agentStatus?.isInUse == true ? "確認中" : "—"))
                            .foregroundStyle(card.companions?.problem != nil ? Color(nsColor: .systemOrange) : .primary)
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(card.companions?.problem ?? "fleetbar（エージェントへのリンク）とスキルの版")
                }
            }
            Toggle("Mac が寝ている間もサーバーで記録する", isOn: Binding(get: { model.recorderEnabled }, set: { model.setRecorderEnabled($0) }))
                .toggleStyle(.checkbox)
                .disabled(!model.agentsEnabled)
                .help("各サーバーにユーザーサービス（Linux は systemd --user の fleetbar-recorder、Mac は LaunchAgent の local.fleetbar.recorder）を置き、10分ごとに CPU・負荷・メモリ・ネットワーク・ディスクを読んで1時間ごとにサーバー上のファイルに書きます。FleetBar がつながると、読めなかったあいだの分を受け取って 24時間・7日 のグラフを埋めます。ポートは開かず root も使いません。オフにするとサービスを止め、そのファイルと記録を消します。")
            if model.recorderEnabled, model.agentsEnabled {
                ForEach(model.cards.filter { !$0.host.isLocal }) { card in
                    HStack(spacing: 6) {
                        Text(card.host.name)
                            .foregroundStyle(.secondary)
                        Text(RecorderLine.text(card.recorder, agentInUse: card.agentStatus?.isInUse == true, now: Date()))
                            .foregroundStyle(RecorderLine.isProblem(card.recorder) ? Color(nsColor: .systemOrange) : .primary)
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(RecorderLine.help(card.recorder))
                }
            }
        }
    }
}

/// A server's recorder, in words. FleetBar hears from it on connect, once
/// the ten minutes after are over, then hourly: the line gives the times of
/// what it last heard, which stay true between, rather than an age that
/// would keep growing until the next check.
enum RecorderLine {
    static func text(_ state: RecorderState?, agentInUse: Bool, now: Date, calendar: Calendar = .current) -> String {
        guard let state else { return agentInUse ? "確認中" : "—" }
        switch state.service {
        case .running:
            guard let status = state.status, let checked = state.checked else { return "記録中" }
            let asked = clock(checked, now: now, calendar: calendar)
            guard let newest = status.newest else { return "記録中（\(status.version)・まだ記録なし、\(asked) に確認）" }
            // A bucket is complete once its ten minutes are over (a test's
            // short interval writes the one still filling: up to the check).
            let recorded = min(Date(timeIntervalSince1970: TimeInterval(newest) + 600), checked)
            return "記録中（\(status.version)・\(clock(recorded, now: now, calendar: calendar)) まで記録、\(asked) に確認）"
        case .stopped: return "止まっています"
        case .off: return "オフ（記録を削除済み）"
        case .unsupported: return "このサーバーでは使えません"
        case let .failed(reason): return "失敗: \(reason)"
        }
    }

    /// "15:30", or "11/30 15:30" on another day than `now`.
    static func clock(_ date: Date, now: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return calendar.isDate(date, inSameDayAs: now) ? time : "\(parts.month ?? 0)/\(parts.day ?? 0) \(time)"
    }

    static func isProblem(_ state: RecorderState?) -> Bool {
        switch state?.service {
        case .stopped, .failed: true
        default: false
        }
    }

    static func help(_ state: RecorderState?) -> String {
        "サーバーの記録サービスがいつまで記録していたかと、FleetBar がそれを確かめた時刻。FleetBar はつながった時、その10分が終わった後、以後1時間ごとに確かめます。"
    }
}

/// How a host is read, in words.
enum AgentPath {
    /// The settings' line for a server's agent.
    static func settingsLine(_ status: AgentStatus) -> String {
        switch status {
        case .inUse, .checking, .installing, .off: status.summary
        case .failed, .unsupported: status.summary + "（MachineStatus で取得）"
        }
    }

    static func isProblem(_ status: AgentStatus) -> Bool {
        switch status {
        case .failed, .unsupported: true
        case .inUse, .checking, .installing, .off: false
        }
    }

    /// The detail window's 「取得方法」.
    static func description(_ status: AgentStatus) -> String {
        switch status {
        case let .inUse(version): "エージェント \(version)（ssh 上で常駐）"
        case .off: "MachineStatus（ssh）、エージェントはオフ"
        default: "MachineStatus（ssh）、エージェント: \(status.summary)"
        }
    }

    /// The same in full, for its tooltip.
    static func help(_ status: AgentStatus) -> String {
        switch status {
        case let .inUse(version): "fleetbar-agent \(version) を ssh のチャネルで常駐させて読んでいます。ラウンドごとにコマンドを起動しません。"
        case .off: "エージェントはオフです（ポップオーバーの設定）。MachineStatus のコマンドで読んでいます。"
        default: "エージェント: \(status.summary)。そのあいだは MachineStatus のコマンドで読んでいます。"
        }
    }
}
