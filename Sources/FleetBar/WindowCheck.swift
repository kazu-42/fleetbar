import AppKit
import FleetBarCore
import SwiftUI

/// `FleetBar --check-windows DIR`: the real app checks its own windows,
/// without anyone clicking. It opens its popover from its own status item,
/// then a detail window for one host of each kind (this Mac, a Linux
/// server, a Mac over SSH) and turns every window to each of its panes,
/// giving each pane a few rounds. It logs each window's frame, its hosting
/// view's fitting size, the size its content needs and the screen's
/// visible frame, writes PNGs of the windows as drawn (light and dark; a
/// pane taller than its window page by page), and exits 1 when a window
/// is collapsed (clearly shorter than it needs while the screen has room)
/// or a pane shows no data. The PNGs show the real hosts and figures, so
/// DIR belongs outside the repository.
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
    /// Set by main.swift: check the popover only, not the detail panes.
    static var popoverOnly = false
    /// Set by main.swift: check only this pane, over every range (the
    /// shorter ranges at the window's own, then 24 hours and 7 days).
    static var pane: StatsModule?
    /// Where the popover's sections sit, recorded while a check runs; nil
    /// for a normal launch, so nothing measures them then.
    private(set) static var sectionTops: SectionTops?
    /// The app's model, set as the app starts.
    static weak var model: MonitorModel?
    /// SwiftUI's action that opens windows, from the popover's view, which
    /// is the first to appear.
    private static var openWindow: OpenWindowAction?

    /// How long the popover stays open before it is measured: a couple of
    /// rounds at the open interval, for real figures in every column.
    private static let settle: Duration = .seconds(6)
    /// Rounds each pane gets before it is captured, so its charts and
    /// tables update at least once.
    private static let roundsPerPane = 2
    /// The longest one step (a window, a pane, its captures) may take
    /// before the watchdog calls it a hang.
    private static let stepLimit: TimeInterval = 20

    static func startIfRequested() {
        guard let directory else { return }
        sectionTops = SectionTops()
        Task { @MainActor in
            exit(await run(directory: directory))
        }
    }

    /// The popover's view appeared; during a check it hands over the action
    /// that opens the detail windows.
    static func popoverAppeared(openWindow action: OpenWindowAction) {
        guard directory != nil else { return }
        openWindow = action
    }

    private static func run(directory: URL) async -> Int32 {
        do {
            try FileManager.default.createDirectory(at: directory.appending(path: "detail"), withIntermediateDirectories: true)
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
        var failed = check(popover, name: "popover", height: popover.frame.height, needs: popoverNeeds)
        failed = checkAlignment() || failed
        await capture(popover, name: "popover", in: directory)
        watchdog.arm("the popover's settings", seconds: stepLimit + agentWait)
        await captureSettings(popover, model: model, in: directory)
        if popoverOnly {
            watchdog.disarm()
            log(failed ? "FAIL: the popover did not pass" : "OK: the popover passed")
            return failed ? 1 : 0
        }

        // One host of each kind, each in its own window. A server's kind
        // comes from its reading: wait for every server's first one (or its
        // failure), or a Linux server read late passes for a Mac.
        watchdog.arm("waiting for the hosts' first readings", seconds: stepLimit)
        let readings = ContinuousClock.now + .seconds(15)
        while model.cards.contains(where: { $0.reading == nil && $0.consecutiveFailures == 0 }), ContinuousClock.now < readings {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let hosts = hostsOfEachKind(model.cards)
        guard !hosts.isEmpty else {
            log("no host to open a detail window for")
            return failed ? 1 : 0
        }
        var windows: [(host: String, kind: String, window: NSWindow)] = []
        for (host, kind) in hosts {
            watchdog.arm("opening the detail window of \(host)", seconds: stepLimit)
            guard let window = await openDetailWindow(host: host) else {
                log("the detail window of \(host) did not open")
                describeWindows()
                return 2
            }
            log("detail window of \(host) (\(kind)) opened: frame \(describe(window.frame)), restorable \(window.isRestorable)")
            windows.append((host, kind, window))
        }
        // Another app brought forward meanwhile (the person goes on working)
        // would cover the windows, and a covered window gets no detail
        // rounds; they float above other apps' windows while the check runs.
        for (_, _, window) in windows {
            window.level = .floating
        }
        for (host, _, window) in windows {
            // A detail window may have any size the person gave it, down to
            // the least its content takes; less than that is collapsed.
            failed = check(window, name: "detail \(host)", height: window.contentLayoutRect.height, needs: DetailWindowContent.minimumSize) || failed
        }

        // Every pane (or the one asked for), in every window that has it,
        // at the same time.
        for module in StatsModule.allCases where pane.map({ $0 == module }) ?? true {
            // A window is hidden for a moment now and then (the appearance
            // switch of a capture, another app coming forward) and holds no
            // detail meanwhile; which panes it has is read once it is back.
            let back = ContinuousClock.now + .seconds(5)
            while windows.contains(where: { model.details[$0.host] == nil }), ContinuousClock.now < back {
                try? await Task.sleep(for: .milliseconds(100))
            }
            for entry in windows where model.details[entry.host] == nil {
                log("pane \(entry.host) / \(module.rawValue): FAIL: the window is covered (frontmost: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))")
                failed = true
            }
            let showing = windows.filter { entry in
                model.details[entry.host].map { DetailModules.shown(for: $0).contains(module) } ?? (module != .battery && module != .sensors)
            }
            guard !showing.isEmpty else { continue }
            watchdog.arm("turning to \(module.rawValue)", seconds: stepLimit)
            let rounds = roundCounts(model)
            for entry in showing {
                model.requestModule(module, host: entry.host)
            }
            await waitForRounds(model, after: rounds, hosts: showing.map(\.host))
            watchdog.arm("checking and capturing \(module.rawValue)", seconds: stepLimit)
            for entry in showing {
                failed = checkPane(entry.window, host: entry.host, module: module, model: model, roundsBefore: rounds[entry.host] ?? 0) || failed
            }
            await capturePanes(showing.map { (host: $0.host, window: $0.window) }, name: module.rawValue, in: directory.appending(path: "detail"))
        }

        // The long ranges, drawn from the history buckets: the CPU pane (or
        // the one asked for) over 24 hours and 7 days, in every window that
        // has it. A host with less history shows its gaps as gaps.
        let longPane = pane ?? .cpu
        let longWindows = windows.filter { entry in
            model.details[entry.host].map { DetailModules.shown(for: $0).contains(longPane) } ?? true
        }
        for range in [HistoryRange.day, .week] where !longWindows.isEmpty {
            watchdog.arm("turning to \(range.label)", seconds: stepLimit)
            let rounds = roundCounts(model)
            for entry in longWindows {
                model.requestModule(longPane, host: entry.host)
                model.requestRange(range, host: entry.host)
            }
            await waitForRounds(model, after: rounds, hosts: longWindows.map(\.host))
            watchdog.arm("checking and capturing \(range.label)", seconds: stepLimit)
            for entry in longWindows {
                let turned = model.requestedRanges[entry.host] == nil
                let buckets = model.details[entry.host]?.history.longRange(range, now: Date())
                log("range \(entry.host) / \(range.label): \(buckets?.own.count ?? 0) buckets, \(buckets?.recorded.count ?? 0) from a recorder — \(turned ? "PASS" : "FAIL: did not turn to it")")
                failed = !turned || failed
                failed = checkPane(entry.window, host: entry.host, module: longPane, model: model, roundsBefore: rounds[entry.host] ?? 0) || failed
            }
            await capturePanes(longWindows.map { (host: $0.host, window: $0.window) }, name: "\(longPane.rawValue)-\(range == .day ? "day" : "week")", in: directory.appending(path: "detail"))
        }
        watchdog.disarm()
        for (host, _, window) in windows {
            log("detail window of \(host): restorable \(window.isRestorable) after its panes")
            window.level = .normal
            window.close()
        }
        log(failed ? "FAIL: a window or pane did not pass" : "OK: every window and pane passed")
        return failed ? 1 : 0
    }

    // MARK: Opening the windows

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

    /// Opens a host's detail window as its column in the popover does.
    private static func openDetailWindow(host: String) async -> NSWindow? {
        guard let openWindow else {
            log("the popover's view never handed over its window action")
            return nil
        }
        openWindow(id: DetailWindow.id, value: host)
        NSApplication.shared.activate()
        return await wait(seconds: 5) { detailWindow(title: host) }
    }

    /// The first host of each kind, in the popover's order.
    private static func hostsOfEachKind(_ cards: [HostCard]) -> [(host: String, kind: String)] {
        var kinds: [String] = []
        var hosts: [(host: String, kind: String)] = []
        for card in cards {
            let kind = card.host.isLocal ? "this Mac" : (card.reading?.kernel == "Linux" ? "a Linux server" : "a Mac or other host over SSH")
            guard !kinds.contains(kind) else { continue }
            kinds.append(kind)
            hosts.append((card.host.name, kind))
        }
        return hosts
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

    // MARK: Rounds

    private static func roundCounts(_ model: MonitorModel) -> [String: Int] {
        Dictionary(model.roundCounts.map { ($0.host.name, $0.counts.rounds) }, uniquingKeysWith: { first, _ in first })
    }

    /// Waits until each of `hosts` has finished `roundsPerPane` rounds
    /// more than in `before`, or a slow host has had its time.
    private static func waitForRounds(_ model: MonitorModel, after before: [String: Int], hosts: [String]) async {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            let now = roundCounts(model)
            if hosts.allSatisfy({ (now[$0] ?? 0) - (before[$0] ?? 0) >= roundsPerPane }) { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The last round's figures reach the views.
        try? await Task.sleep(for: .milliseconds(300))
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

    /// Logs where each section's title sits in each column of the real
    /// popover and says whether they fail to line up: more than a point
    /// apart in a row.
    private static func checkAlignment() -> Bool {
        guard let spreads = sectionTops?.spreads(), !spreads.isEmpty else {
            log("alignment: no section reported where it is")
            return true
        }
        var failed = false
        for row in spreads {
            let tops = row.tops.map { String(format: "%.1f", $0) }.joined(separator: ", ")
            let apart = row.spread > 1
            failed = failed || apart
            log("alignment: \(row.section.rawValue) titles at y \(tops) in the columns — \(apart ? String(format: "FAIL: %.1f pt apart", row.spread) : "PASS")")
        }
        return failed
    }

    /// Logs one pane of one window and says whether it failed: its window
    /// took the turn to the pane and shows the host's detail, not
    /// "loading", after its rounds.
    private static func checkPane(_ window: NSWindow, host: String, module: StatsModule, model: MonitorModel, roundsBefore: Int) -> Bool {
        let rounds = (roundCounts(model)[host] ?? 0) - roundsBefore
        let turned = model.requestedModules[host] == nil
        let hasData = model.details[host]?.reading != nil
        var size = "no scroll view"
        if let scroll = paneScrollView(in: window), let document = scroll.documentView {
            size = String(format: "content %.0f tall in %.0f visible (%d page%@)", document.frame.height, scroll.contentView.bounds.height, pageOffsets(scroll).count, pageOffsets(scroll).count == 1 ? "" : "s")
        }
        // A window another app covers is hidden by design (no detail rounds
        // for it), so it shows "loading": say so rather than blame the pane.
        let covered = !window.occlusionState.contains(.visible)
        let failures = [
            turned ? nil : "did not turn to it",
            hasData ? nil : (covered ? "shows no data: the window was covered (frontmost: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))" : "shows no data"),
        ].compactMap(\.self)
        log("pane \(host) / \(module.rawValue): window \(describe(window.frame)), \(size), \(rounds) rounds while shown — \(failures.isEmpty ? "PASS" : "FAIL: " + failures.joined(separator: ", "))")
        return !failures.isEmpty
    }

    /// The scroll view of the window's pane: the outermost one, around the
    /// pane's own tables.
    private static func paneScrollView(in window: NSWindow) -> NSScrollView? {
        var queue: [NSView] = window.contentView.map { [$0] } ?? []
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scroll = view as? NSScrollView { return scroll }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// The offsets of the visible pages of a pane, from the top.
    private static func pageOffsets(_ scroll: NSScrollView) -> [CGFloat] {
        let content = scroll.documentView?.frame.height ?? 0
        let visible = scroll.contentView.bounds.height
        guard visible > 0, content > visible + 1 else { return [0] }
        let pages = Int((content / visible).rounded(.up))
        return (0 ..< pages).map { min(CGFloat($0) * visible, content - visible) }
    }

    /// Scrolls the pane so the page `offset` from the top shows.
    private static func scroll(_ scroll: NSScrollView, toOffset offset: CGFloat) {
        guard let document = scroll.documentView else { return }
        let visible = scroll.contentView.bounds.height
        let y = document.isFlipped ? offset : document.frame.height - visible - offset
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y)))
        scroll.reflectScrolledClipView(scroll.contentView)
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
    /// The longest the check waits for the servers' agents to be checked
    /// (or installed) before it shows them.
    private static let agentWait: TimeInterval = 15

    /// The popover with its settings shown, the servers' agents among
    /// them, once each agent is checked; the person's choice to show the
    /// settings or not is put back after.
    private static func captureSettings(_ popover: NSWindow, model: MonitorModel, in directory: URL) async {
        let deadline = ContinuousClock.now + .seconds(agentWait)
        while model.cards.contains(where: { $0.agentStatus == .checking || $0.agentStatus == .installing }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        let key = "showSettings"
        let shown = UserDefaults.standard.bool(forKey: key)
        if !shown { UserDefaults.standard.set(true, forKey: key) }
        try? await Task.sleep(for: .seconds(1.5))
        for card in model.cards where !card.host.isLocal {
            log("agent of \(card.host.name): \(card.agentStatus.map(AgentPath.settingsLine) ?? "—")")
        }
        await capture(popover, name: "popover-settings", in: directory)
        if !shown { UserDefaults.standard.set(false, forKey: key) }
        try? await Task.sleep(for: .seconds(1))
    }

    private static func capture(_ window: NSWindow, name: String, in directory: URL) async {
        let original = NSApp.appearance
        defer { NSApp.appearance = original }
        for (suffix, appearance) in appearances {
            NSApp.appearance = NSAppearance(named: appearance)
            try? await Task.sleep(for: .milliseconds(800))
            save(window, to: directory.appending(path: "\(name)-\(suffix).png"))
        }
    }

    /// Every window's pane in light and in dark, page by page from the top.
    private static func capturePanes(_ windows: [(host: String, window: NSWindow)], name: String, in directory: URL) async {
        let original = NSApp.appearance
        defer { NSApp.appearance = original }
        for (suffix, appearance) in appearances {
            NSApp.appearance = NSAppearance(named: appearance)
            try? await Task.sleep(for: .milliseconds(800))
            for (host, window) in windows {
                guard let pane = paneScrollView(in: window) else {
                    save(window, to: directory.appending(path: "\(slug(host))-\(name)-\(suffix).png"))
                    continue
                }
                for (page, offset) in pageOffsets(pane).enumerated() {
                    scroll(pane, toOffset: offset)
                    try? await Task.sleep(for: .milliseconds(300))
                    save(window, to: directory.appending(path: "\(slug(host))-\(name)-\(suffix)-\(page + 1).png"))
                }
                scroll(pane, toOffset: 0)
            }
        }
    }

    private static let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    private static func slug(_ name: String) -> String {
        name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
    }

    private static func save(_ window: NSWindow, to url: URL) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let drawn = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]).map(\.rawValue) ?? "?"
        if write(window, to: url) {
            log("wrote \(url.path) (window appearance \(drawn))")
        } else {
            log("could not capture \(url.lastPathComponent)")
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
