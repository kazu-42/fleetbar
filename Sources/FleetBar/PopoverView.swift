import AppKit
import FleetBarCore
import SwiftUI

struct PopoverView: View {
    let model: MonitorModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = model.hostsError {
                Label {
                    Text("hosts.json を読み込めません: \(error)")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            }
            if model.cards.isEmpty {
                Text("監視中のホストはありません")
                    .foregroundStyle(.secondary)
            } else if model.cards.count > 1 {
                ScrollView {
                    cardList
                }
                .frame(height: 700)
            } else {
                cardList
            }
            Divider()
            FooterView(model: model)
        }
        .padding(12)
        .frame(width: StatsMetrics.popupWidth + 24)
        .background {
            WindowVisibilityReader { visible in
                model.setPopoverOpen(visible)
            }
        }
        .onAppear {
            model.popoverContentAppeared()
        }
    }

    private var cardList: some View {
        VStack(spacing: 8) {
            ForEach(model.cards) { card in
                HostColumnView(card: card) { _ in
                    openDetail(card.host.name)
                }
                    .contextMenu {
                        Button("詳細ウィンドウを開く") {
                            openDetail(card.host.name)
                        }
                        Button("「\(card.host.name)」を削除", role: .destructive) {
                            model.removeHost(named: card.host.name)
                        }
                    }
            }
        }
    }
}

extension PopoverView {
    /// Opens (or brings forward) the host's detail window. FleetBar has no
    /// Dock icon, so it activates itself for the window to come to the
    /// front; the popover closes as it loses focus.
    private func openDetail(_ hostName: String) {
        openWindow(id: DetailWindow.id, value: hostName)
        NSApplication.shared.activate()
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
