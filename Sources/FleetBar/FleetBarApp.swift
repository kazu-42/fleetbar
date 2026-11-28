import AppKit
import FleetBarCore
import SwiftUI

/// One menu bar icon; everything else lives in its popover.
struct FleetBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: MonitorModel

    init() {
        let model = MonitorModel()
        model.start()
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
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // FleetBar.app sets LSUIElement; a bare binary started from a shell
        // needs the same policy to stay out of the Dock.
        NSApp.setActivationPolicy(.accessory)
    }
}
