import AppKit
import FleetBarCore
import Observation
import os
import ServiceManagement

/// The app's state on the main actor: the host workers, when each one runs
/// next, and what the icon and the popover show.
///
/// Only `icon` changes while the popover is closed, and only when the
/// symbol actually changes; the cards are published while it is open.
@MainActor
@Observable
final class MonitorModel {
    enum PauseReason: Hashable {
        case displaysAsleep
        case sessionInactive
        case systemAsleep
    }

    private(set) var icon = MenuBarIcon.gauge(.empty)
    private(set) var cards: [HostCard] = []
    /// What each detail window on screen shows, by host name.
    private(set) var details: [String: HostDetail] = [:]
    /// The module a host's detail window turns to when it opens or comes
    /// forward, asked for by a section button in the popover.
    private(set) var requestedModules: [String: StatsModule] = [:]
    /// hosts.json could not be read or written.
    private(set) var hostsError: String?
    private(set) var openInterval: Int
    private(set) var closedInterval: Int
    private(set) var lowPowerMode: Bool
    private(set) var sshAliases: [String] = []
    private(set) var launchAtLoginEnabled = false
    /// Registered, but waiting for approval in System Settings.
    private(set) var launchAtLoginNeedsApproval = false
    /// Why the last change of the setting failed.
    private(set) var launchAtLoginMessage: String?
    /// Servers are read by FleetBar's agent where it works (the default),
    /// or always by MachineStatus's commands.
    private(set) var agentsEnabled: Bool

    @ObservationIgnored private var workers: [HostWorker] = []
    @ObservationIgnored private var popoverOpen = false
    @ObservationIgnored private var pauseReasons: Set<PauseReason> = []
    /// Set at the end of `--bench`; the app never stops sampling.
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private let store: HostStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let controlDirectory: URL?
    @ObservationIgnored private let agentBundle = AgentBundle.app()
    @ObservationIgnored private var events: SystemEvents?
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "monitor")

    private enum Keys {
        static let openInterval = "openInterval"
        static let closedInterval = "closedInterval"
        static let agentsEnabled = "agentsEnabled"
    }

    /// `controlDirectory` and `agents` replace the app's own for `--bench`,
    /// which keeps its own ssh master connections and may run without the
    /// agents.
    init(store: HostStore = HostStore(), defaults: UserDefaults = .standard, controlDirectory: URL?? = nil, agents: Bool? = nil) {
        self.store = store
        self.defaults = defaults
        agentsEnabled = agents ?? (defaults.object(forKey: Keys.agentsEnabled) as? Bool ?? true)
        openInterval = RefreshPolicy.validated(
            defaults.integer(forKey: Keys.openInterval),
            choices: RefreshPolicy.openChoices,
            fallback: RefreshPolicy.defaultOpenInterval
        )
        closedInterval = RefreshPolicy.validated(
            defaults.integer(forKey: Keys.closedInterval),
            choices: RefreshPolicy.closedChoices,
            fallback: RefreshPolicy.defaultClosedInterval
        )
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        self.controlDirectory = controlDirectory ?? CommandRunner.prepareControlDirectory()
    }

    /// Starts every host with one round now and begins watching the
    /// system and hosts.json.
    func start() {
        events = SystemEvents(model: self)
        do {
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        } catch {
            logger.error("Could not create \(self.store.directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        // hosts.json is replaced by a rename (by the app or the CLI), which
        // changes its directory; an editor that writes in place is caught
        // when the popover opens.
        watcher = DirectoryWatcher(directory: store.directory) { [weak self] in
            self?.reloadHosts()
        }
        reloadHosts()
    }

    // MARK: - Events

    func setPopoverOpen(_ open: Bool) {
        guard open != popoverOpen else { return }
        popoverOpen = open
        logger.info("Popover \(open ? "opened" : "closed", privacy: .public)")
        if open {
            reloadHosts()
            let aliases = SSHConfig.aliases()
            if aliases != sshAliases { sshAliases = aliases }
            refreshLaunchAtLogin()
            publishCards()
            // Fresh numbers right away instead of at the next tick.
            workers.forEach(kick)
        } else {
            workers.forEach(scheduleNext)
        }
    }

    func setPaused(_ reason: PauseReason, _ paused: Bool) {
        let wasPaused = !pauseReasons.isEmpty
        if paused {
            pauseReasons.insert(reason)
        } else {
            pauseReasons.remove(reason)
        }
        let isPaused = !pauseReasons.isEmpty
        guard isPaused != wasPaused else { return }
        logger.info("\(isPaused ? "Paused" : "Resumed", privacy: .public) (\(String(describing: reason), privacy: .public))")
        if isPaused {
            for worker in workers {
                worker.cancelTimer()
            }
        } else {
            workers.forEach(kick)
        }
    }

    func setLowPowerMode(_ enabled: Bool) {
        guard enabled != lowPowerMode else { return }
        lowPowerMode = enabled
        workers.forEach(scheduleNext)
    }

    func setOpenInterval(_ seconds: Int) {
        guard seconds != openInterval, RefreshPolicy.openChoices.contains(seconds) else { return }
        openInterval = seconds
        defaults.set(seconds, forKey: Keys.openInterval)
        workers.forEach(scheduleNext)
    }

    /// Turns the servers' agents on or off: every server's loop starts
    /// again, with its agent or with MachineStatus alone. An agent already
    /// running ends with its loop.
    func setAgentsEnabled(_ enabled: Bool) {
        guard enabled != agentsEnabled else { return }
        agentsEnabled = enabled
        defaults.set(enabled, forKey: Keys.agentsEnabled)
        logger.info("Agents \(enabled ? "on" : "off", privacy: .public)")
        let remote = workers.filter { !$0.host.isLocal }
        guard !remote.isEmpty else { return }
        let visible = Dictionary(uniqueKeysWithValues: remote.map { ($0.host.name, $0.visibleDetailWindows) })
        workers = workers.map { worker in
            guard !worker.host.isLocal else { return worker }
            worker.stop()
            let next = makeWorker(for: worker.host)
            next.visibleDetailWindows = visible[worker.host.name] ?? []
            return next
        }
        for worker in workers where worker.lastOutcome == nil {
            kick(worker)
        }
        publishCards()
    }

    func setClosedInterval(_ seconds: Int) {
        guard seconds != closedInterval, RefreshPolicy.closedChoices.contains(seconds) else { return }
        closedInterval = seconds
        defaults.set(seconds, forKey: Keys.closedInterval)
        workers.forEach(scheduleNext)
    }

    /// One of `host`'s detail windows came on screen or went off it
    /// (closed, minimised, fully covered). While one is visible that host
    /// runs at the open interval with the detail probes; the others keep
    /// their own pace.
    func setDetailVisible(_ visible: Bool, host name: String, window: Int) {
        guard let worker = workers.first(where: { $0.host.name == name }) else { return }
        let wasVisible = worker.detailVisible
        if visible {
            worker.visibleDetailWindows.insert(window)
        } else {
            worker.visibleDetailWindows.remove(window)
        }
        guard worker.detailVisible != wasVisible else { return }
        logger.info("Detail window of \(name, privacy: .public) \(visible ? "visible" : "hidden", privacy: .public)")
        if worker.detailVisible {
            details[name] = worker.detail
            kick(worker)
        } else {
            details[name] = nil
            scheduleNext(worker)
        }
    }

    // MARK: - Pacing

    /// The pace of one host: the open interval while the popover or that
    /// host's detail window is on screen.
    private func context(for worker: HostWorker) -> RefreshContext {
        RefreshContext(
            popoverOpen: popoverOpen || worker.detailVisible,
            lowPowerMode: lowPowerMode,
            paused: !pauseReasons.isEmpty,
            openInterval: openInterval,
            closedInterval: closedInterval
        )
    }

    /// Starts a round now unless paused or one is already running; the
    /// running round's result schedules the next one with the new context.
    /// Only the open popover lists the card's processes, and only a
    /// visible detail window runs the detail probes.
    private func kick(_ worker: HostWorker) {
        guard !stopped, pauseReasons.isEmpty, !worker.inFlight else { return }
        worker.trigger(RoundRequest(processes: popoverOpen, detail: worker.detailVisible))
    }

    /// Arms the worker's next round, counted from the end of its last one,
    /// so a changed interval neither restarts nor skips the wait.
    private func scheduleNext(_ worker: HostWorker) {
        worker.cancelTimer()
        guard !stopped, !worker.inFlight else { return }
        guard let outcome = worker.lastOutcome, let lastFinished = worker.lastFinished else {
            kick(worker)
            return
        }
        let context = context(for: worker)
        guard let delay = RefreshPolicy.delay(
            after: outcome,
            previous: worker.previousOutcome,
            consecutiveFailures: worker.consecutiveFailures,
            context: context
        ) else {
            return
        }
        let remaining = delay - (ContinuousClock.now - lastFinished).seconds
        guard remaining > 0 else {
            kick(worker)
            return
        }
        let tolerance = RefreshPolicy.tolerance(for: delay, popoverOpen: context.popoverOpen)
        worker.timer = Task { [weak self, weak worker] in
            try? await Task.sleep(for: .seconds(remaining), tolerance: .seconds(tolerance))
            guard !Task.isCancelled, let self, let worker else { return }
            self.kick(worker)
        }
    }

    private func finish(_ workerID: UUID, _ report: RoundReport) {
        let result = report.result
        // A worker removed while its round ran is gone; drop the result.
        guard let worker = workers.first(where: { $0.id == workerID }) else { return }
        let failuresBefore = worker.consecutiveFailures
        worker.record(report)
        // Debug level costs nothing unless streamed: `log stream --level debug
        // --predicate 'subsystem == "local.fleetbar.FleetBar"'` shows the pace.
        logger.debug("Round \(String(describing: result.outcome), privacy: .public) for \(worker.host.name, privacy: .public), failures \(worker.consecutiveFailures), popover \(self.popoverOpen ? "open" : "closed", privacy: .public)")
        if worker.consecutiveFailures == MenuBarIcon.warningThreshold {
            logger.notice("\(worker.host.name, privacy: .public) is not answering")
        } else if failuresBefore >= MenuBarIcon.warningThreshold, worker.consecutiveFailures == 0 {
            logger.notice("\(worker.host.name, privacy: .public) is answering again")
        }
        updateIcon()
        if popoverOpen {
            publishCard(of: worker)
        }
        if worker.detailVisible {
            details[worker.host.name] = worker.detail
        }
        scheduleNext(worker)
    }

    // MARK: - Hosts

    /// Rereads hosts.json and starts or stops workers to match it. While
    /// the file cannot be read the running workers carry on and the error
    /// shows in the popover and as the warning icon.
    func reloadHosts() {
        do {
            let hosts = try store.load()
            setHostsError(nil)
            apply(hosts)
        } catch {
            setHostsError(describeHostsError(error))
            logger.error("Could not read hosts.json: \(self.hostsError ?? "", privacy: .public)")
        }
        updateIcon()
    }

    func addHost(alias: String) {
        edit { hosts in
            guard !hosts.contains(where: { $0.ssh == alias }) else { return hosts }
            return try HostList.adding(HostEntry(name: HostList.unusedName(alias, in: hosts), ssh: alias), to: hosts)
        }
    }

    func addThisMac() {
        edit { hosts in
            guard !hosts.contains(where: \.isLocal) else { return hosts }
            return try HostList.adding(HostEntry(name: HostList.unusedName(HostEntry.thisMac.name, in: hosts)), to: hosts)
        }
    }

    func removeHost(named name: String) {
        edit { hosts in
            try HostList.removing(named: name, from: hosts)
        }
    }

    func isMonitored(_ name: String) -> Bool {
        workers.contains { $0.host.name == name }
    }

    /// Aliases from ~/.ssh/config that no card monitors yet.
    var addableAliases: [String] {
        let monitored = Set(cards.compactMap(\.host.ssh))
        return sshAliases.filter { !monitored.contains($0) }
    }

    var canAddThisMac: Bool {
        !cards.contains { $0.host.isLocal }
    }

    func openHostsFile() {
        do {
            try store.createIfMissing()
        } catch {
            setHostsError(describeHostsError(error))
            return
        }
        if !NSWorkspace.shared.open(store.url) {
            // No app claims .json files here.
            NSWorkspace.shared.open(
                [store.url],
                withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                configuration: NSWorkspace.OpenConfiguration()
            )
        }
    }

    /// Applies `change` to the list on disk (the CLI may have changed it
    /// since the app read it) and saves the result. Nothing is written
    /// while the file cannot be read, so a broken file is never replaced.
    private func edit(_ change: ([HostEntry]) throws -> [HostEntry]) {
        do {
            let hosts = try change(store.load())
            try store.save(hosts)
            setHostsError(nil)
            apply(hosts)
        } catch {
            setHostsError(describeHostsError(error))
        }
        updateIcon()
    }

    private func apply(_ hosts: [HostEntry]) {
        guard hosts != workers.map(\.host) else { return }
        let next = hosts.map { host in
            workers.first { $0.host == host } ?? makeWorker(for: host)
        }
        for worker in workers where !next.contains(where: { $0 === worker }) {
            worker.stop()
            details[worker.host.name] = nil
        }
        workers = next
        for worker in workers where worker.lastOutcome == nil {
            kick(worker)
        }
        publishCards()
    }

    private func makeWorker(for host: HostEntry) -> HostWorker {
        HostWorker(host: host, controlDirectory: controlDirectory, agents: agentsEnabled ? agentBundle : nil) { [weak self] id, result in
            await self?.finish(id, result)
        }
    }

    private func setHostsError(_ message: String?) {
        if hostsError != message { hostsError = message }
    }

    // MARK: - Publishing

    private func updateIcon() {
        let next = MenuBarIcon.state(for: workers.map(\.iconInput), configurationError: hostsError != nil)
        if next != icon { icon = next }
    }

    /// Asks the host's detail window to show `module`; the window takes
    /// the request when it opens or is already open.
    func requestModule(_ module: StatsModule, host name: String) {
        requestedModules[name] = module
    }

    /// The module asked for since the window last looked, once.
    func takeRequestedModule(host name: String) -> StatsModule? {
        requestedModules.removeValue(forKey: name)
    }

    private func publishCards() {
        guard popoverOpen else { return }
        let next = workers.map(\.card)
        if next != cards { cards = next }
    }

    /// The popover's content appeared. Publishes the latest cards even if
    /// the window's notifications never said it opened, so the popover
    /// cannot come up empty; pacing still follows the window's state.
    func popoverContentAppeared() {
        let next = workers.map(\.card)
        if next != cards { cards = next }
    }

    private func publishCard(of worker: HostWorker) {
        guard let index = cards.firstIndex(where: { $0.id == worker.host.name }) else {
            publishCards()
            return
        }
        let card = worker.card
        if cards[index] != card { cards[index] = card }
    }

    // MARK: - Headless (--bench)

    /// Starts every host with the popover held open or closed, or one
    /// host's detail window held visible, and without the system and
    /// hosts.json observers, so nothing changes the pace. False when
    /// `detailHost` is not monitored.
    func startHeadless(popoverOpen open: Bool, detailHost: String? = nil) -> Bool {
        if open {
            setPopoverOpen(true)
        } else {
            reloadHosts()
        }
        guard let detailHost else { return true }
        guard workers.contains(where: { $0.host.name == detailHost }) else { return false }
        setDetailVisible(true, host: detailHost, window: 0)
        return true
    }

    /// Every host has finished a round past its first baseline.
    var everyHostSampled: Bool {
        workers.allSatisfy { $0.lastOutcome == .status || $0.lastOutcome == .empty }
    }

    var roundCounts: [(host: HostEntry, counts: HostWorker.RoundCounts, agent: AgentStatus?)] {
        workers.map { ($0.host, $0.counts, $0.agentStatus) }
    }

    func resetRoundCounts() {
        workers.forEach { $0.resetCounts() }
    }

    /// Schedules no further rounds and waits, at most `limit`, for the
    /// running ones to finish and the loops to close what they keep open
    /// (the agents' ssh), so their children are reaped and counted.
    func stopSampling(limit: Duration = .seconds(15)) async {
        stopped = true
        workers.forEach { $0.cancelTimer() }
        let deadline = ContinuousClock.now + limit
        while workers.contains(where: \.inFlight), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        for worker in workers {
            await worker.finish()
        }
    }

    // MARK: - Launch at login

    /// SMAppService registers whatever binary asks, even one outside an app
    /// bundle, so a bare `swift run` binary is refused here instead.
    private var isAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    func refreshLaunchAtLogin() {
        guard isAppBundle else { return }
        let status = SMAppService.mainApp.status
        let enabled = status == .enabled || status == .requiresApproval
        if enabled != launchAtLoginEnabled { launchAtLoginEnabled = enabled }
        let needsApproval = status == .requiresApproval
        if needsApproval != launchAtLoginNeedsApproval { launchAtLoginNeedsApproval = needsApproval }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard isAppBundle else {
            setLaunchAtLoginMessage("ログイン時起動は FleetBar.app から起動したときだけ設定できます（scripts/make-app.sh で作成し、open build/FleetBar.app で起動）。")
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            setLaunchAtLoginMessage(nil)
        } catch {
            logger.error("Launch at login: \(error.localizedDescription, privacy: .public)")
            setLaunchAtLoginMessage("ログイン時起動を変更できませんでした: \(error.localizedDescription)")
        }
        refreshLaunchAtLogin()
    }

    private func setLaunchAtLoginMessage(_ message: String?) {
        if launchAtLoginMessage != message { launchAtLoginMessage = message }
    }
}

extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
