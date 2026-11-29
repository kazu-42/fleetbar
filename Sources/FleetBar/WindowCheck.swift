import AppKit
import FleetBarCore
import SwiftUI

/// `FleetBar --check-windows DIR`: the real app checks its own windows,
/// without anyone clicking. It opens its popover from its own status item,
/// then one detail window, lets a few rounds come in, logs each window's
/// frame, its hosting view's fitting size, the size its content needs and
/// the screen's visible frame, writes PNGs of the windows as drawn (light
/// and dark), and exits 1 when a window is collapsed: clearly shorter than
/// it needs while the screen has room. The PNGs show the real hosts and
/// figures, so DIR belongs outside the repository.
///
/// A window that hangs the app (a layout that never settles holds the main
/// thread) is caught by a watchdog on another queue: after `stepLimit` it
/// samples the process into DIR/hang-sample.txt and exits 4.
///
/// A capture draws the window's own views, which needs no Screen Recording
/// permission. The window server draws materials, so a capture lays the
/// views over the window background colour instead.
@MainActor
enum WindowCheck {
    /// Set by main.swift before the app starts; nil for a normal launch.
    static var directory: URL?
    /// The app's model, set as the app starts.
    static weak var model: MonitorModel?

    /// How long a window stays open before it is measured: a few rounds at
    /// the open interval, for real figures in every column.
    private static let settle: Duration = .seconds(8)
    /// The longest one window's step may take, settling and captures
    /// included, before the watchdog calls it a hang.
    private static let stepLimit: TimeInterval = 20

    static func startIfRequested() {
        guard let directory else { return }
        Task { @MainActor in
            exit(await run(directory: directory))
        }
    }

    private static func run(directory: URL) async -> Int32 {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            log("cannot create \(directory.path): \(error.localizedDescription)")
            return 2
        }
        guard let model else {
            log("the app's model is missing")
            return 2
        }
        let watchdog = Watchdog(sampleFile: directory.appending(path: "hang-sample.txt"))
        watchdog.arm("finding the status item and opening the popover", seconds: stepLimit)
        guard let button = await wait(seconds: 10, for: statusButton) else {
            log("FleetBar's status item was not found")
            describeWindows()
            return 2
        }
        guard let popover = await openPopover(with: button) else {
            log("the popover did not open")
            describeWindows()
            return 2
        }
        log("popover opened: frame \(describe(popover.frame))")
        watchdog.arm("the popover", seconds: stepLimit)
        try? await Task.sleep(for: settle)
        let popoverNeeds = popoverNatural(model: model, width: popover.frame.width)
        var collapsed = check(popover, name: "popover", height: popover.frame.height, needs: popoverNeeds)
        await capture(popover, name: "popover", in: directory)

        guard let host = model.cards.first?.host.name else {
            log("no host to open a detail window for")
            return collapsed ? 1 : 0
        }
        watchdog.arm("the detail window", seconds: stepLimit)
        model.openDetailWindow(host: host)
        guard let detail = await wait(seconds: 5, for: { detailWindow(title: host) }) else {
            log("the detail window did not open")
            describeWindows()
            return 2
        }
        log("detail window opened: frame \(describe(detail.frame)), restorable \(detail.isRestorable)")
        try? await Task.sleep(for: settle)
        // A detail window may have any size the person gave it, down to the
        // least its content takes; less than that is collapsed.
        collapsed = check(detail, name: "detail", height: detail.contentLayoutRect.height, needs: DetailWindowContent.minimumSize) || collapsed
        await capture(detail, name: "detail", in: directory)
        watchdog.disarm()
        log(collapsed ? "FAIL: a window is collapsed" : "OK: no window is collapsed")
        return collapsed ? 1 : 0
    }

    // MARK: Opening the popover

    /// Opens the popover as a click in the menu bar does. The button's own
    /// click opens it where the app draws its status item itself. On
    /// macOS 27 the menu bar draws the item in another process and hands a
    /// click to the app as a request for the item's "expanded interface",
    /// which SwiftUI answers with the popover's window; the app makes that
    /// request itself when the click opens nothing.
    private static func openPopover(with button: NSStatusBarButton) async -> NSWindow? {
        button.performClick(nil)
        if let window = await wait(seconds: 2, for: popoverWindow) {
            log("the status item's performClick opened the popover")
            return window
        }
        let request = NSSelectorFromString("_requestExpandedInterfaceSession")
        guard let item = statusItem(of: button), item.responds(to: request) else {
            log("performClick opened nothing, and the status item takes no request for its window")
            return nil
        }
        item.perform(request)
        if let window = await wait(seconds: 3, for: popoverWindow) {
            log("performClick opened nothing; the status item's request for its window (\(NSStringFromSelector(request))) opened the popover")
            return window
        }
        return nil
    }

    /// The window of the MenuBarExtra, once it is on screen.
    private static func popoverWindow() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.className.contains("MenuBarExtraWindow") }
    }

    /// The status item behind the button, through its window (AppKit
    /// keeps no public way back to it).
    private static func statusItem(of button: NSStatusBarButton) -> NSStatusItem? {
        guard let window = button.window, window.responds(to: NSSelectorFromString("statusItem")) else { return nil }
        return window.value(forKey: "statusItem") as? NSStatusItem
    }

    /// The button of the status item in the menu bar. SwiftUI keeps more
    /// status bar windows, off screen, than the one that shows.
    private static func statusButton() -> NSStatusBarButton? {
        NSApp.windows.lazy
            .filter { window in
                window.isVisible && window.frame.width > 0 && window.frame.height > 0
                    && NSScreen.screens.contains { $0.frame.intersects(window.frame) }
            }
            .compactMap { firstView(NSStatusBarButton.self, in: $0.contentView) }
            .first
    }

    private static func detailWindow(title: String) -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.title == title }
    }

    private static func firstView<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let match = view as? V { return match }
        return view.subviews.lazy.compactMap { firstView(type, in: $0) }.first
    }

    private static func wait<T>(seconds: Double, for find: () -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let found = find() { return found }
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        return find()
    }

    // MARK: Measuring

    /// The popover's content laid out off screen at its full height, never
    /// scrolled: the height its window should have where the screen allows.
    private static func popoverNatural(model: MonitorModel, width: CGFloat) -> CGSize {
        let showSettings = UserDefaults.standard.bool(forKey: "showSettings")
        let hosting = NSHostingView(rootView: PopoverContent(model: model, showSettings: .constant(showSettings), scrolls: false))
        hosting.frame = CGRect(x: 0, y: 0, width: width, height: 100)
        return hosting.fittingSize
    }

    /// Logs the window's sizes and says whether it is collapsed: `height`
    /// clearly less than `needs` while the screen has room.
    private static func check(_ window: NSWindow, name: String, height: CGFloat, needs: CGSize) -> Bool {
        let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let hosting = firstView(named: "HostingView", in: window.contentView) ?? window.contentView
        let fitting = hosting?.fittingSize ?? .zero
        let intrinsic = hosting?.intrinsicContentSize ?? .zero
        let collapsed = PopoverLayout.isCollapsed(height: height, natural: needs.height, available: visible.height)
        log("\(name): frame \(describe(window.frame)), measured height \(String(format: "%.0f", height)), hosting view fitting \(describe(fitting)) intrinsic \(describe(intrinsic)), needs \(describe(needs)), screen visible \(describe(visible))\(collapsed ? " — COLLAPSED" : "")")
        return collapsed
    }

    private static func firstView(named part: String, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view.className.contains(part) { return view }
        return view.subviews.lazy.compactMap { firstView(named: part, in: $0) }.first
    }

    private static func describeWindows() {
        for window in NSApp.windows {
            log("  window \(window.className) \"\(window.title)\" visible \(window.isVisible) level \(window.level.rawValue) frame \(describe(window.frame))")
        }
    }

    // MARK: Capturing

    /// The window in light and in dark appearance. The app's appearance
    /// changes, not the window's: SwiftUI keeps a detail window's own
    /// appearance to itself, so setting it there left the frame dark and
    /// the content light.
    private static func capture(_ window: NSWindow, name: String, in directory: URL) async {
        let original = NSApp.appearance
        defer { NSApp.appearance = original }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            try? await Task.sleep(for: .milliseconds(1_000))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let url = directory.appending(path: "\(name)-\(suffix).png")
            let drawn = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]).map(\.rawValue) ?? "?"
            if write(window, to: url) {
                log("wrote \(url.path) (window appearance \(drawn))")
            } else {
                log("could not capture the \(name) (\(suffix))")
            }
        }
    }

    private static func write(_ window: NSWindow, to url: URL) -> Bool {
        guard let content = window.contentView else { return false }
        // The frame view, with the title bar of a titled window.
        let view = content.superview ?? content
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0, let drawn = view.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
        view.cacheDisplay(in: bounds, to: drawn)
        guard let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: drawn.pixelsWide, pixelsHigh: drawn.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            return false
        }
        // In points before the context is made, so it draws at the
        // window's scale and not into a corner.
        image.size = bounds.size
        guard let context = NSGraphicsContext(bitmapImageRep: image) else { return false }
        var background = NSColor.windowBackgroundColor.cgColor
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            background = NSColor.windowBackgroundColor.cgColor
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.setFillColor(background)
        context.cgContext.fill(CGRect(origin: .zero, size: bounds.size))
        drawn.draw(in: CGRect(origin: .zero, size: bounds.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = image.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    // MARK: Output

    private static func describe(_ rect: CGRect?) -> String {
        guard let rect else { return "none" }
        return String(format: "%.0f×%.0f at (%.0f, %.0f)", rect.width, rect.height, rect.minX, rect.minY)
    }

    private static func describe(_ size: CGSize) -> String {
        String(format: "%.0f×%.0f", size.width, size.height)
    }

    private static func log(_ text: String) {
        print("check-windows: \(text)")
        fflush(stdout)
    }
}

/// Ends `--check-windows` when a step hangs. A window whose layout never
/// settles holds the main thread, so the check itself can never say it is
/// stuck; this timer runs on another queue, and when the armed step is
/// past its deadline it samples the process (the main thread's stack shows
/// what keeps laying out) and exits 4.
final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var step: String?
    private var deadline: Date?
    private let sampleFile: URL
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

    init(sampleFile: URL) {
        self.sampleFile = sampleFile
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.fireIfLate()
        }
        timer.resume()
    }

    /// Gives `step` `seconds` from now.
    func arm(_ step: String, seconds: TimeInterval) {
        lock.withLock {
            self.step = step
            deadline = Date().addingTimeInterval(seconds)
        }
    }

    func disarm() {
        lock.withLock {
            step = nil
            deadline = nil
        }
    }

    private func fireIfLate() {
        let late: String? = lock.withLock {
            guard let deadline, Date() > deadline else { return nil }
            return step
        }
        guard let late else { return }
        timer.cancel()
        print("check-windows: HANG: \(late) did not finish in time; the main thread is stuck. Sampling it…")
        fflush(stdout)
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = [String(getpid()), "3", "-file", sampleFile.path]
        sample.standardOutput = FileHandle.nullDevice
        sample.standardError = FileHandle.nullDevice
        if (try? sample.run()) != nil {
            sample.waitUntilExit()
            print("check-windows: wrote \(sampleFile.path)")
        } else {
            print("check-windows: could not run /usr/bin/sample")
        }
        fflush(stdout)
        _exit(4)
    }
}
