import AppKit
import FleetBarCore
import SwiftUI

/// The popover, as Stats' "Combined modules" popup: its header, then one
/// column per host side by side, and the settings behind the header's
/// gear.
struct PopoverView: View {
    let model: MonitorModel
    @Environment(\.openWindow) private var openWindow
    /// A per-user convenience; the settings are a click away either way.
    @AppStorage("showSettings") private var showSettings = false

    var body: some View {
        PopoverContent(model: model, showSettings: $showSettings, open: openDetail)
            .background {
                WindowVisibilityReader { visible in
                    model.setPopoverOpen(visible)
                }
            }
            .onAppear {
                model.popoverContentAppeared()
            }
            .onChange(of: model.pendingDetailWindow) {
                if let host = model.takePendingDetailWindow() {
                    openDetail(host, module: nil)
                }
            }
    }
}

/// What the popover shows, without the observers of its window: the
/// window check lays it out off screen to learn its natural size.
struct PopoverContent: View {
    let model: MonitorModel
    @Binding var showSettings: Bool
    var open: (_ host: String, _ module: StatsModule?) -> Void = { _, _ in }
    /// False lays the columns out at their full height, never scrolled.
    var scrolls = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeader(showSettings: $showSettings)
            if let error = model.hostsError {
                Label {
                    Text("hosts.json を読み込めません: \(error)")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.caption)
                .foregroundStyle(StatsPalette.down)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: StatsMetrics.popupWidth - 2 * StatsMetrics.margin, alignment: .leading)
                .padding(.horizontal, StatsMetrics.margin)
                .padding(.top, 6)
            }
            if model.cards.isEmpty {
                Text("監視中のホストはありません")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: StatsMetrics.popupWidth, height: 80)
            } else {
                HostColumns(
                    cards: model.cards,
                    open: open,
                    remove: { model.removeHost(named: $0) },
                    maxHeight: HostColumns.screenLimit(settings: showSettings),
                    scrolls: scrolls
                )
            }
            // A pending approval or a failed change shows the settings
            // whatever the gear says.
            if showSettings || model.launchAtLoginNeedsApproval || model.launchAtLoginMessage != nil {
                Divider()
                FooterView(model: model)
                    .padding(StatsMetrics.margin)
            }
        }
        .padding(4)
    }
}

extension PopoverView {
    /// Opens (or brings forward) the host's detail window, at `module` if
    /// one is given. FleetBar has no Dock icon, so it activates itself for
    /// the window to come to the front; the popover closes as it loses
    /// focus.
    private func openDetail(_ hostName: String, module: StatsModule?) {
        if let module {
            model.requestModule(module, host: hostName)
        }
        openWindow(id: DetailWindow.id, value: hostName)
        NSApplication.shared.activate()
    }
}

/// Stats' popup header: Activity Monitor on the left, the title, and the
/// settings on the right.
struct PopoverHeader: View {
    @Binding var showSettings: Bool

    var body: some View {
        StatsPopupHeader(title: "FleetBar") {
            StatsIconButton(symbol: "chart.bar.fill", help: "アクティビティモニタを開きます") {
                Self.openActivityMonitor()
            }
        } trailing: {
            StatsIconButton(
                symbol: "gearshape.fill",
                help: showSettings ? "設定を隠します" : "設定（更新間隔、ホストの追加、ログイン時に起動、終了）を表示します"
            ) {
                showSettings.toggle()
            }
        }
    }

    private static func openActivityMonitor() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// The hosts side by side, one Stats column each. Up to four fit; more
/// scroll sideways. A screen too short for the columns scrolls them.
///
/// The popover's window takes the size its content asks for, and a scroll
/// view asks for no particular height, so the columns measure themselves
/// and the scroll area takes their height, up to `maxHeight`
/// (`PopoverLayout.scrollHeight`). The measurement is part of the layout:
/// it runs only when the columns change, never while the popover is
/// closed, since the model publishes nothing then.
struct HostColumns: View {
    let cards: [HostCard]
    /// Opens a host's detail window, at a module or where it was.
    var open: (_ host: String, _ module: StatsModule?) -> Void = { _, _ in }
    /// Removes a host from hosts.json; nil leaves the item out.
    var remove: ((String) -> Void)?
    /// The tallest the columns may be; the screen's height by default.
    var maxHeight: CGFloat = HostColumns.screenLimit(settings: false)
    /// False lays the columns out at their full height, never scrolled.
    var scrolls = true
    /// The columns' own height, as last laid out; 0 until then.
    @State private var naturalHeight: CGFloat = 0

    static let visibleColumns = 4

    var body: some View {
        let shown = min(cards.count, Self.visibleColumns)
        // Columns plus the hairlines between them.
        let width = CGFloat(shown) * StatsMetrics.popupWidth + CGFloat(max(0, shown - 1))
        if scrolls {
            let height = PopoverLayout.scrollHeight(natural: naturalHeight, limit: maxHeight)
            ScrollView(cards.count > Self.visibleColumns ? [.horizontal, .vertical] : .vertical) {
                row
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: ColumnsHeightKey.self, value: proxy.size.height)
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onPreferenceChange(ColumnsHeightKey.self) { height in
                // Whole points, so rounding never leaves a sliver to scroll.
                let measured = height.rounded(.up)
                if measured != naturalHeight { naturalHeight = measured }
            }
            .frame(width: width, height: height)
        } else {
            row
                .frame(width: width, alignment: .leading)
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                if index > 0 {
                    Divider()
                }
                HostColumnView(card: card) { module in
                    open(card.host.name, module)
                }
                .contextMenu {
                    Button("詳細ウィンドウを開く") {
                        open(card.host.name, nil)
                    }
                    if let remove {
                        Button("「\(card.host.name)」を削除", role: .destructive) {
                            remove(card.host.name)
                        }
                    }
                }
            }
        }
    }

    /// The visible screen less the popover's header, its margins and, when
    /// shown, the settings.
    static func screenLimit(settings: Bool) -> CGFloat {
        PopoverLayout.limit(visibleHeight: NSScreen.main.map { $0.visibleFrame.height } ?? 800, settingsShown: settings)
    }
}

/// The height of the columns inside their scroll view.
private struct ColumnsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Tells the model whether the popover's window is on screen. The
/// MenuBarExtra keeps its window (and this view) between openings, so
/// appearance callbacks are not a reliable signal; the window's own
/// notifications are.
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var observers: [any NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            guard let window else {
                onChange?(false)
                return
            }
            let names = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.willCloseNotification,
            ]
            for name in names {
                let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] notification in
                    let closing = notification.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated {
                        self?.report(closing: closing)
                        // Ordering out follows resigning key; look again
                        // once the window has settled.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            MainActor.assumeIsolated { self?.report(closing: false) }
                        }
                    }
                }
                observers.append(token)
            }
            report(closing: false)
        }

        private func report(closing: Bool) {
            guard let window, !closing else {
                onChange?(false)
                return
            }
            let visible = window.isVisible && (window.isKeyWindow || window.occlusionState.contains(.visible))
            onChange?(visible)
        }
    }
}
