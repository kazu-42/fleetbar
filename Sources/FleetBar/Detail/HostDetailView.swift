import AppKit
import FleetBarCore
import SwiftUI

/// The detail window's scene: one window per host, keyed by its name.
enum DetailWindow {
    static let id = "host-detail"
}

enum DetailSection: String, CaseIterable, Identifiable {
    case cpu
    case memory
    case network
    case gpu
    case disk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "メモリ"
        case .network: "ネットワーク"
        case .gpu: "GPU"
        case .disk: "ディスク"
        }
    }
}

/// What a `WindowGroup(for:)` window holds. A window restored or opened
/// without a host closes itself.
struct DetailWindowRoot: View {
    let model: MonitorModel
    let hostName: String?
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        if let hostName {
            DetailWindowContent(model: model, hostName: hostName)
        } else {
            Color.clear
                .frame(width: 1, height: 1)
                .onAppear { dismissWindow() }
        }
    }
}

struct DetailWindowContent: View {
    let model: MonitorModel
    let hostName: String
    @State private var section: DetailSection = .cpu
    @State private var range: HistoryRange = .fiveMinutes

    var body: some View {
        Group {
            if let detail = model.details[hostName] {
                HostDetailView(detail: detail, section: $section, range: $range)
            } else if model.cards.contains(where: { $0.host.name == hostName }) || model.isMonitored(hostName) {
                ProgressView("読み込み中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "「\(hostName)」は監視していません",
                    systemImage: "questionmark.circle",
                    description: Text("hosts.json から外されたホストです。")
                )
            }
        }
        .frame(minWidth: 760, idealWidth: 960, minHeight: 560, idealHeight: 760)
        .navigationTitle(hostName)
        .background {
            DetailWindowObserver { visible, window in
                model.setDetailVisible(visible, host: hostName, window: window)
            }
        }
    }
}

/// A host's detail: the header, the sections and the range picker. A pure
/// function of its values, so it can also be rendered off screen.
struct HostDetailView: View {
    let detail: HostDetail
    @Binding var section: DetailSection
    @Binding var range: HistoryRange
    /// The end of the charts' range; the screenshot renderer fixes it.
    var now = Date()
    /// The renderer lays a section out at its full height instead.
    var scrollable = true

    var body: some View {
        let samples = detail.history.samples(in: range, now: now)
        let span = now.addingTimeInterval(-range.seconds) ... now
        VStack(spacing: 0) {
            DetailHeader(detail: detail)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            Divider()
            HStack(spacing: 12) {
                Picker("項目", selection: $section) {
                    ForEach(DetailSection.allCases) { section in
                        Text(section.label).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 440)
                Spacer()
                Text("期間")
                    .foregroundStyle(.secondary)
                Picker("期間", selection: $range) {
                    ForEach(HistoryRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                .help("すべてのグラフの表示期間")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
            if scrollable {
                ScrollView {
                    content(samples: samples, span: span)
                }
            } else {
                content(samples: samples, span: span)
            }
        }
    }

    private func content(samples: [HistorySample], span: ClosedRange<Date>) -> some View {
        Group {
            switch section {
            case .cpu:
                CPUSection(detail: detail, samples: samples, span: span)
            case .memory:
                MemorySection(detail: detail, samples: samples, span: span, range: range, now: now)
            case .network:
                NetworkSection(detail: detail, samples: samples, span: span)
            case .gpu:
                GPUSection(detail: detail, samples: samples, span: span)
            case .disk:
                DiskSection(detail: detail)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DetailHeader: View {
    let detail: HostDetail

    var body: some View {
        let reading = detail.reading
        let reachable = detail.consecutiveFailures == 0 && reading != nil
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(detail.host.name)
                        .font(.title2.weight(.semibold))
                    Label(
                        reachable ? "応答あり" : (detail.consecutiveFailures > 0 ? "応答なし（\(detail.consecutiveFailures)回連続）" : "取得中"),
                        systemImage: reachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(reachable ? .green : (detail.consecutiveFailures > 0 ? .red : .secondary))
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                    GridRow {
                        item("ホスト名", reading?.hostname ?? "—")
                        item("OS", reading?.release ?? "—")
                    }
                    GridRow {
                        item("カーネル", reading?.kernel ?? "—")
                        item("稼働時間", reading.map { Format.uptime($0.uptimeSeconds) } ?? "—")
                    }
                    GridRow {
                        item("最終ラウンド", lastRound)
                        item("取得方法", detail.host.isLocal ? "このMacのカーネルから直接" : "ssh（MachineStatus）")
                    }
                }
                .font(.callout)
            }
            Spacer()
        }
    }

    private var lastRound: String {
        guard let attempt = detail.lastAttempt else { return "—" }
        var text = attempt.formatted(HostCardView.timeFormat)
        if let trip = detail.lastRoundTrip {
            text += String(format: "（所要 %.2f 秒）", trip)
        }
        return text
    }

    @ViewBuilder
    private func item(_ label: String, _ value: String) -> some View {
        Text(label)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
        Text(value)
            .textSelection(.enabled)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(value)
    }
}

/// Reports whether the window around it is on screen for a person to see:
/// visible, not minimised and not fully covered. A closing window reports
/// false.
struct DetailWindowObserver: NSViewRepresentable {
    let onChange: @MainActor (_ visible: Bool, _ window: Int) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    static func dismantleNSView(_ view: ObserverView, coordinator: ()) {
        view.reportGone()
    }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool, Int) -> Void)?
        private var observers: [any NSObjectProtocol] = []
        private var windowNumber: Int?
        private var lastReport: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            guard let window else {
                reportGone()
                return
            }
            windowNumber = window.windowNumber
            let names = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.willCloseNotification,
            ]
            for name in names {
                let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] notification in
                    let closing = notification.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated {
                        self?.report(closing: closing)
                    }
                }
                observers.append(token)
            }
            report(closing: false)
        }

        private func report(closing: Bool) {
            guard let window else { return }
            let visible = !closing && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
            guard visible != lastReport else { return }
            lastReport = visible
            onChange?(visible, windowNumber ?? window.windowNumber)
        }

        func reportGone() {
            guard lastReport == true, let windowNumber else { return }
            lastReport = false
            onChange?(false, windowNumber)
        }
    }
}

extension MemoryBreakdown.Kind {
    /// Activity Monitor's names where it has them.
    var label: String {
        switch self {
        case .used: "使用済み"
        case .app: "アプリケーションメモリ"
        case .wired: "確保されているメモリ"
        case .compressed: "圧縮"
        case .tagStorage: "タグ領域（MTE）"
        case .cached: "キャッシュされたファイル"
        case .buffers: "バッファ"
        case .available: "利用可能"
        case .free: "空き"
        }
    }

    var color: Color {
        switch self {
        case .used, .app: .blue
        case .wired: .orange
        case .compressed: .purple
        case .tagStorage: .brown
        case .cached, .buffers: .teal
        case .available: .green
        case .free: .gray
        }
    }
}

extension MemoryPressure {
    var label: String {
        switch self {
        case .normal: "正常"
        case .warning: "注意"
        case .critical: "危険"
        }
    }

    var color: Color {
        switch self {
        case .normal: .green
        case .warning: .orange
        case .critical: .red
        }
    }
}
