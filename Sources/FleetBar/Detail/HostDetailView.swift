import AppKit
import FleetBarCore
import SwiftUI

/// The detail window's scene: one window per host, keyed by its name.
enum DetailWindow {
    static let id = "host-detail"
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
    @State private var module: StatsModule = .cpu
    @State private var range: HistoryRange = .fiveMinutes

    /// The least the window's content takes (`--check-windows` holds the
    /// window to it).
    static let minimumSize = CGSize(width: 760, height: 560)

    var body: some View {
        // One container, never a Group: a Group hands its modifiers to each
        // of its children, so the window's observer below would belong to
        // whichever of them shows. What shows depends on what the observer
        // reports (the window becomes visible, the detail arrives, the pane
        // replaces "loading"), so every report would remove the observer
        // that made it and add a new one, which reports again: the layout
        // never settles and the app hangs. Here the observer lives as long
        // as the window.
        ZStack {
            if let detail = model.details[hostName] {
                HostDetailView(detail: detail, module: $module, range: $range)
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
        .frame(minWidth: Self.minimumSize.width, idealWidth: 960, minHeight: Self.minimumSize.height, idealHeight: 760)
        .navigationTitle(hostName)
        .onChange(of: model.requestedModules[hostName], initial: true) {
            if let requested = model.takeRequestedModule(host: hostName) {
                module = requested
            }
        }
        .onChange(of: model.requestedRanges[hostName], initial: true) {
            if let requested = model.takeRequestedRange(host: hostName) {
                range = requested
            }
        }
        .background {
            DetailWindowObserver { visible, window in
                model.setDetailVisible(visible, host: hostName, window: window)
            }
        }
    }
}

/// A host's detail as Stats v3's monitoring pane: a sidebar with the host
/// and its modules, and the selected module's dashboard and sections under
/// a bar with its name and the range picker. A pure function of its
/// values, so it can also be rendered off screen.
struct HostDetailView: View {
    let detail: HostDetail
    @Binding var module: StatsModule
    @Binding var range: HistoryRange
    /// The end of the charts' range; the screenshot renderer fixes it.
    var now = Date()
    /// The renderer lays a pane out at its full height instead.
    var scrollable = true

    var body: some View {
        let samples = range.tier == nil ? detail.history.samples(in: range, now: now) : []
        let long = LongRangeHistory(detail.history, range: range, now: now)
        let span = now.addingTimeInterval(-range.seconds) ... now
        let modules = DetailModules.shown(for: detail)
        HStack(alignment: .top, spacing: 0) {
            DetailSidebar(detail: detail, modules: modules, module: $module)
            Divider()
            VStack(spacing: 0) {
                ModuleBar(module: modules.contains(module) ? module : .cpu, range: $range)
                Divider()
                if scrollable {
                    ScrollView {
                        content(samples: samples, span: span, long: long)
                    }
                } else {
                    content(samples: samples, span: span, long: long)
                }
            }
        }
    }

    private func content(samples: [HistorySample], span: ClosedRange<Date>, long: LongRangeHistory?) -> some View {
        Group {
            switch module {
            case .cpu:
                CPUSection(detail: detail, samples: samples, span: span, long: long)
            case .memory:
                MemorySection(detail: detail, samples: samples, span: span, range: range, now: now, long: long)
            case .network:
                NetworkSection(detail: detail, samples: samples, span: span, long: long)
            case .gpu:
                GPUSection(detail: detail, samples: samples, span: span, long: long)
            case .disk:
                DiskSection(detail: detail, samples: samples, span: span, long: long)
            case .sensors:
                SensorsSection(detail: detail)
            case .battery:
                BatterySection(detail: detail)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The modules a host's detail window offers: the sensors only where an
/// agent reads temperatures, the battery only where the host has one.
enum DetailModules {
    static func shown(for detail: HostDetail) -> [StatsModule] {
        var modules: [StatsModule] = [.cpu, .gpu, .memory, .disk, .network]
        if detail.reading?.temperatures.isEmpty == false {
            modules.append(.sensors)
        }
        if detail.reading?.battery != nil {
            modules.append(.battery)
        }
        return modules
    }
}

/// The module's name with its symbol, and the range of every chart.
struct ModuleBar: View {
    let module: StatsModule
    @Binding var range: HistoryRange

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: module.symbol)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(module.label)
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            Text("期間")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Picker("期間", selection: $range) {
                ForEach(HistoryRange.allCases) { range in
                    Text(range.label).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 310)
            .help("すべてのグラフの表示期間。24時間は1分ごと、7日は10分ごとの平均です")
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}

/// Stats' sidebar: the host on top, its modules with their symbols, and
/// how the host is read at the bottom.
struct DetailSidebar: View {
    let detail: HostDetail
    let modules: [StatsModule]
    @Binding var module: StatsModule

    static let width: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            host
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 12)
            VStack(spacing: 2) {
                ForEach(modules) { item in
                    SidebarItem(module: item, selected: item == module) {
                        module = item
                    }
                }
            }
            .padding(.horizontal, 8)
            Spacer(minLength: 16)
            facts
                .padding(14)
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.03))
    }

    private var reachable: Bool {
        detail.consecutiveFailures == 0 && detail.reading != nil
    }

    private var host: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(detail.host.name)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(2)
            StatusChip(
                text: reachable ? "UP" : (detail.consecutiveFailures > 0 ? "DOWN" : "…"),
                ok: reachable || detail.consecutiveFailures == 0
            )
            .help(reachable ? "応答あり" : (detail.consecutiveFailures > 0 ? "応答なし（\(detail.consecutiveFailures)回連続）" : "取得中"))
            if let reading = detail.reading {
                VStack(alignment: .leading, spacing: 1) {
                    Text(reading.hostname)
                    Text(reading.release)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help("\(reading.hostname) · \(reading.release)")
            }
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 6) {
            fact("カーネル", detail.reading?.kernel ?? "—")
            fact("起動してから", detail.reading.map { Format.uptime($0.uptimeSeconds) } ?? "—")
            fact("最終ラウンド", lastRound)
            fact(
                "取得方法",
                detail.host.isLocal ? "このMacのカーネルから直接" : AgentPath.description(detail.agentStatus ?? .checking),
                help: detail.host.isLocal ? nil : AgentPath.help(detail.agentStatus ?? .checking),
                lines: 3
            )
        }
    }

    private var lastRound: String {
        guard let attempt = detail.lastAttempt else { return "—" }
        var text = attempt.formatted(StatsFormat.time)
        if let trip = detail.lastRoundTrip {
            text += String(format: "（%.2f 秒）", trip)
        }
        return text
    }

    private func fact(_ label: String, _ value: String, help: String? = nil, lines: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(lines)
                .truncationMode(lines == 1 ? .middle : .tail)
                .fixedSize(horizontal: false, vertical: lines > 1)
                .textSelection(.enabled)
                .help(help ?? value)
        }
    }
}

/// One module in the sidebar: its symbol and name, the accent colour when
/// selected, as Stats' settings window draws them.
struct SidebarItem: View {
    let module: StatsModule
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: module.symbol)
                    .font(.system(size: 14))
                    .frame(width: 18, height: 18)
                Text(module.label)
                    .font(.system(size: 13))
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(
                selected ? Color(nsColor: .selectedContentBackgroundColor) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            // FleetBar starts with its menu bar item only; a detail window
            // left open when it quit or crashed is not reopened at launch.
            // (SwiftUI's restorationBehavior needs macOS 15, and a scene
            // cannot depend on the version.)
            window.isRestorable = false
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
