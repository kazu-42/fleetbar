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
