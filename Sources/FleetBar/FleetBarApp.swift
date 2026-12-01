import AppKit
import FleetBarCore
import SwiftUI

/// One menu bar icon; everything else lives in its popover.
struct FleetBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: MonitorModel

    init() {
        // A --check-windows run beside the app shows the app's history and
        // adds none of its own to it.
        let history = HistoryStore(mode: WindowCheck.directory == nil ? .write : .readOnly)
        let model = MonitorModel(history: history)
        model.start()
        WindowCheck.model = model
        // The CLI's snapshots come from the app the person runs, not from
        // a --check-windows run beside it.
        if WindowCheck.directory == nil {
            model.serveSnapshots()
            AppDelegate.model = model
        }
        _model = State(initialValue: model)
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            // The label reads only `icon`, which changes when the symbol
            // does, so the menu bar is redrawn only then. No animation.
            Image(systemName: model.icon.symbolName)
                .accessibilityLabel(model.icon == .warning ? "FleetBar: 応答のないホストがあります" : "FleetBar")
        }
        .menuBarExtraStyle(.window)

        // One resizable window per host, opened from its card; opening it
        // again brings the existing one forward. None is brought back at
        // launch (its observer marks it not restorable): FleetBar starts
        // with its menu bar item only.
        WindowGroup("ホストの詳細", id: DetailWindow.id, for: String.self) { $hostName in
            DetailWindowRoot(model: model, hostName: hostName)
        }
        .defaultSize(width: 960, height: 780)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The model serving the snapshot socket, which goes when the app does.
    @MainActor static var model: MonitorModel?

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Self.model?.stopServingSnapshots()
            Self.model?.saveHistoryForQuit()
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // FleetBar.app sets LSUIElement; a bare binary started from a shell
        // needs the same policy to stay out of the Dock.
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            WindowCheck.startIfRequested()
        }
    }
}
