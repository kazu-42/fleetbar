import AppKit
@testable import FleetBar
import FleetBarCore
import SwiftUI
import Testing

/// The detail window's observer reports whether the window is visible, and
/// what the window shows depends on that report: "loading" until the
/// detail arrives, then the pane. The observer must outlive that switch.
/// When it was attached to a Group, each of the Group's children took its
/// own copy, so each report replaced the observer that made it; the new
/// one reported again, and an open detail window hung the app in a layout
/// that never settled.
@MainActor
@Suite(.serialized) struct DetailWindowTests {
    @Test func theObserverOutlivesTheSwitchFromLoadingToThePane() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-detail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = HostStore(url: directory.appending(path: "hosts.json"))
        try store.save([HostEntry.thisMac])
        let defaults = try #require(UserDefaults(suiteName: "fleetbar-detail-test-\(UUID().uuidString)"))
        let model = MonitorModel(store: store, defaults: defaults)
        model.reloadHosts()
        let host = HostEntry.thisMac.name

        // A window lays its content out in a container, as here; there the
        // children of a Group are separate items.
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            DetailWindowContent(model: model, hostName: host)
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        settle(hosting)
        #expect(model.details[host] == nil, "the window starts with \"loading\"")
        let before = try #require(observers(in: hosting).first, "the window's observer is in the view tree")

        // The window comes on screen: the detail arrives and the pane
        // replaces "loading".
        model.setDetailVisible(true, host: host, window: window.windowNumber)
        settle(hosting)
        #expect(model.details[host] != nil, "the pane shows")
        let after = observers(in: hosting)
        #expect(after.count == 1)
        #expect(after.first === before, "the observer was replaced when the content switched")
        model.setDetailVisible(false, host: host, window: window.windowNumber)
    }

    private func settle(_ view: NSView) {
        for _ in 0 ..< 5 {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func observers(in view: NSView) -> [DetailWindowObserver.ObserverView] {
        ((view as? DetailWindowObserver.ObserverView).map { [$0] } ?? []) + view.subviews.flatMap { observers(in: $0) }
    }
}
