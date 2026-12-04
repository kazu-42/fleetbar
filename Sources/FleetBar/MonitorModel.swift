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
    /// The range a host's detail window turns to, asked for by
    /// `--check-windows`.
    private(set) var requestedRanges: [String: HistoryRange] = [:]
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
    /// The servers' agents get the fleet's snapshot with each round and
    /// fleetbar with its skill there, so the agents on those servers can
    /// use fleetbar too (the default).
    private(set) var fleetSharing: Bool
    /// 「Mac が寝ている間もサーバーで記録する」: each server read by its
    /// agent runs the recorder as a user service.
    private(set) var recorderEnabled: Bool

    @ObservationIgnored private var workers: [HostWorker] = []
    @ObservationIgnored private var popoverOpen = false
    @ObservationIgnored private var pauseReasons: Set<PauseReason> = []
    /// Set at the end of `--bench`; the app never stops sampling.
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private let store: HostStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let controlDirectory: URL?
    @ObservationIgnored private let agentBundle = AgentBundle.app()
    /// The hosts' minute and ten-minute history on disk; nil keeps it in
    /// memory only (the tests).
    @ObservationIgnored private let historyStore: HistoryStore?
    /// Whether hosts.json has been applied once, after which histories of
    /// hosts no longer in it are removed.
    @ObservationIgnored private var historyPruned = false
    /// The host list came from hosts.json itself, not from the default a
    /// missing file gives: only a list someone wrote removes histories, so
    /// a file that is gone for a moment (an editor saving it) deletes none.
    @ObservationIgnored private var hostsListed = true
    /// `--bench` and the tests: no recorder is installed or asked.
    @ObservationIgnored private var headless = false
    /// macOS's network path (the app only) and its latest changes.
    @ObservationIgnored private var pathWatcher: PathWatcher?
    @ObservationIgnored private(set) var pathLog = PathLog()
    /// The path was not satisfied at some point since This Mac's last
    /// round: that round had no way out, however briefly.
    @ObservationIgnored private var pathDropped = false
    /// The latest resume or path change: the servers' rounds from before
    /// it tell nothing about This Mac's way out now.
    @ObservationIgnored private var evidenceSince = Date.distantPast
    @ObservationIgnored private var lastPathKick: ContinuousClock.Instant?
    @ObservationIgnored private var events: SystemEvents?
    @ObservationIgnored private var snapshotServer: SnapshotServer?
    /// `refresh` requests waiting for rounds to finish.
    @ObservationIgnored private var roundWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "monitor")

    private enum Keys {
        static let openInterval = "openInterval"
        static let closedInterval = "closedInterval"
        static let agentsEnabled = "agentsEnabled"
        static let fleetSharing = "fleetSharing"
        static let serverRecorder = "serverRecorder"
    }

    /// `controlDirectory` and `agents` replace the app's own for `--bench`,
    /// which keeps its own ssh master connections and may run without the
    /// agents.
    init(store: HostStore = HostStore(), defaults: UserDefaults = .standard, controlDirectory: URL?? = nil, agents: Bool? = nil, history: HistoryStore? = nil) {
        self.store = store
        self.defaults = defaults
        historyStore = history
        agentsEnabled = agents ?? (defaults.object(forKey: Keys.agentsEnabled) as? Bool ?? true)
        fleetSharing = defaults.object(forKey: Keys.fleetSharing) as? Bool ?? true
        recorderEnabled = defaults.object(forKey: Keys.serverRecorder) as? Bool ?? true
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
        pathWatcher = PathWatcher { [weak self] state, date in
            Task { @MainActor in self?.pathChanged(state, at: date) }
        }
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
                // Nothing is read until the resume: the stretch up to its
                // first round is a gap in the history, however short.
                worker.historyBreak = true
            }
        } else {
            // What the path did meanwhile is part of the gap; whether This
            // Mac gets out now, the servers' rounds from here on tell.
            pathDropped = false
            evidenceSince = Date()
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

    /// Shares the fleet with the servers' agents, or stops: from the next
    /// round on each server's agent gets the fleet's snapshot (and, on its
    /// first such round, fleetbar and its skill), or nothing more.
    func setFleetSharing(_ enabled: Bool) {
        guard enabled != fleetSharing else { return }
        fleetSharing = enabled
        defaults.set(enabled, forKey: Keys.fleetSharing)
        logger.info("Fleet sharing \(enabled ? "on" : "off", privacy: .public)")
        publishCards()
    }

    /// Runs the recorder on the servers, or stops it: from the next round
    /// on each server's service is installed and started, or stopped and
    /// removed with its history.
    func setRecorderEnabled(_ enabled: Bool) {
        guard enabled != recorderEnabled else { return }
        recorderEnabled = enabled
        defaults.set(enabled, forKey: Keys.serverRecorder)
        logger.info("Server recorder \(enabled ? "on" : "off", privacy: .public)")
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
        worker.trigger(request(for: worker, processes: popoverOpen))
    }

    /// A round for `worker`: the fleet line and, for the app's own servers,
    /// the recorder setting and where its history starts.
    private func request(for worker: HostWorker, processes: Bool) -> RoundRequest {
        let recorder = managesRecorder && agentsEnabled && !worker.host.isLocal
        return RoundRequest(
            processes: processes,
            detail: worker.detailVisible,
            fleet: fleetLine(for: worker),
            recorder: recorder ? recorderEnabled : nil,
            historySince: recorder && recorderEnabled ? worker.historySince : nil
        )
    }

    /// The servers' recorders are the app's to install and remove: not a
    /// `--bench` run's or a test's, nor a `--check-windows` run beside the
    /// app (it writes no history).
    private var managesRecorder: Bool {
        !headless && historyStore?.mode == .write
    }

    // MARK: - The fleet for the servers' agents

    /// The fleet's snapshot for `worker`'s server, as its agent gets it
    /// with the round: every host's latest reading, cut to what placement
    /// needs. nil for This Mac, without agents or with sharing off.
    func fleetLine(for worker: HostWorker) -> String? {
        guard fleetSharing, agentsEnabled, !worker.host.isLocal else { return nil }
        let snapshot = snapshot(hosts: nil, processes: false, maxAge: FleetSnapshot.defaultMaxAge)
        let line = FleetLine(
            generatedAt: snapshot.generatedAt,
            you: worker.host.name,
            intervalSeconds: RefreshPolicy.interval(context(for: worker)),
            refreshed: worker.answeredRefresh,
            hosts: snapshot.hosts.map(FleetLine.Host.init)
        )
        guard let text = line.text else {
            logger.error("The fleet line for \(worker.host.name, privacy: .public) is longer than an agent reads")
            return nil
        }
        return text
    }

    /// A server's agent asks for the hosts to be read now (fleetbar there
    /// ran with --refresh): at most once per server every few seconds, the
    /// hosts' rounds run as for a local refresh, then the server gets the
    /// fleet line that answers it.
    func remoteRefresh(_ event: AgentEvent, from workerID: UUID) async {
        guard fleetSharing, let worker = workers.first(where: { $0.id == workerID }) else { return }
        // Asked again within a few seconds: what the last refresh read is
        // the answer.
        let recent = worker.lastRemoteRefresh.map { (ContinuousClock.now - $0).seconds < RefreshPlan.minimumInterval } ?? false
        if !recent {
            worker.lastRemoteRefresh = .now
            logger.info("\(worker.host.name, privacy: .public) asks for a refresh")
            _ = await refresh(hosts: event.hosts, processes: false, maxAge: 0, timeout: SnapshotRequest.defaultTimeout)
        }
        guard workers.contains(where: { $0 === worker }) else { return }
        worker.answeredRefresh = event.id
        if let line = fleetLine(for: worker), !worker.link.send(line) {
            logger.notice("Could not answer \(worker.host.name, privacy: .public)'s refresh: its agent's stream is gone")
        }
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
        var link: Bool?
        if worker.host.isLocal {
            link = LocalLink.verdict(
                path: pathLog.current,
                droppedSinceLastRound: pathDropped,
                servers: workers.filter { !$0.host.isLocal }.map(\.evidence),
                since: evidenceSince
            )
            pathDropped = false
        }
        let closed = worker.record(report, link: link)
        historyStore?.append(closed, key: worker.historyKey)
        if let backfill = report.backfill, !backfill.isEmpty {
            let taken = worker.backfillHistory(backfill)
            historyStore?.append(taken, key: worker.historyKey)
            logger.notice("Took \(taken.count) of the recorder's \(backfill.count) buckets for \(worker.host.name, privacy: .public)")
        }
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
        wakeRoundWaiters()
    }

    // MARK: - Hosts

    /// Rereads hosts.json and starts or stops workers to match it. While
    /// the file cannot be read the running workers carry on and the error
    /// shows in the popover and as the warning icon.
    func reloadHosts() {
        do {
            let hosts = try store.load()
            setHostsError(nil)
            hostsListed = FileManager.default.fileExists(atPath: store.url.path)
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

    /// A host's history as the model holds it.
    func history(of name: String) -> HostHistory? {
        workers.first { $0.host.name == name }?.history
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
        defer { pruneHistory(keeping: hosts) }
        guard hosts != workers.map(\.host) else { return }
        var created: [HostWorker] = []
        let next = hosts.map { host in
            workers.first { $0.host == host } ?? {
                let worker = makeWorker(for: host)
                created.append(worker)
                return worker
            }()
        }
        let removed = workers.filter { worker in !next.contains { $0 === worker } }
        for worker in removed {
            worker.stop()
            details[worker.host.name] = nil
        }
        for worker in created where worker.host.isLocal {
            worker.pathLog = pathLog
        }
        // A renamed host keeps its history; a new one reads its own back.
        for worker in created {
            if let previous = removed.first(where: { $0.historyKey == worker.historyKey }) {
                worker.adoptHistory(previous.history)
                worker.historyReady = true
            } else {
                loadHistory(for: worker)
            }
        }
        let keys = Set(next.map(\.historyKey))
        for worker in removed where hostsListed && !keys.contains(worker.historyKey) {
            historyStore?.remove(key: worker.historyKey)
        }
        workers = next
        for worker in workers where worker.lastOutcome == nil {
            kick(worker)
        }
        publishCards()
    }

    // MARK: - This Mac's network path

    /// macOS reported the network path (once at the start, then on each
    /// change). A path back, or onto another interface, runs the servers'
    /// rounds now (at most every 10 s), so whether This Mac gets out shows
    /// in seconds rather than after a failing server's back-off.
    func pathChanged(_ state: PathState, at date: Date) {
        guard let change = pathLog.record(state, at: date) else { return }
        logger.notice("Network path \(state.status.rawValue, privacy: .public) via \(state.interface?.rawValue ?? "none", privacy: .public)")
        if !state.isSatisfied { pathDropped = true }
        evidenceSince = date
        for worker in workers where worker.host.isLocal {
            worker.pathLog = pathLog
            if worker.detailVisible { details[worker.host.name] = worker.detail }
            if popoverOpen { publishCard(of: worker) }
        }
        guard state.isSatisfied, change.from != nil, pauseReasons.isEmpty else { return }
        let now = ContinuousClock.now
        guard lastPathKick.map({ (now - $0).seconds >= 10 }) ?? true else { return }
        lastPathKick = now
        for worker in workers where !worker.host.isLocal {
            kick(worker)
        }
    }

    // MARK: - History on disk

    /// Reads `worker`'s history back in the background and adds it to what
    /// its rounds have put in since.
    private func loadHistory(for worker: HostWorker) {
        guard let historyStore else {
            worker.historyReady = true
            return
        }
        let key = worker.historyKey
        let id = worker.id
        Task.detached(priority: .utility) { [weak self] in
            let buckets = historyStore.load(key: key, now: Date())
            await self?.history(buckets, loadedFor: id)
        }
    }

    private func history(_ buckets: [HistoryBucket], loadedFor id: UUID) {
        guard let worker = workers.first(where: { $0.id == id }) else { return }
        worker.historyReady = true
        guard !buckets.isEmpty else { return }
        worker.loadHistory(buckets)
        logger.info("Read \(buckets.count) history buckets of \(worker.host.name, privacy: .public)")
        if worker.detailVisible {
            details[worker.host.name] = worker.detail
        }
    }

    /// Once hosts.json has been read, the histories of hosts no longer in
    /// it go.
    private func pruneHistory(keeping hosts: [HostEntry]) {
        guard !historyPruned, hostsListed, let historyStore else { return }
        historyPruned = true
        historyStore.prune(keeping: Set(hosts.map(HistoryStore.key(for:))))
    }

    /// The app is quitting: the buckets still open are written as they
    /// stand, so the minutes before a relaunch are kept.
    func saveHistoryForQuit() {
        guard let historyStore else { return }
        for worker in workers {
            historyStore.append(worker.history.openBuckets, key: worker.historyKey)
        }
        historyStore.flush()
    }

    private func makeWorker(for host: HostEntry) -> HostWorker {
        HostWorker(
            host: host,
            controlDirectory: controlDirectory,
            agents: agentsEnabled ? agentBundle : nil,
            events: { [weak self] id, event in
                Task { @MainActor in await self?.remoteRefresh(event, from: id) }
            },
            deliver: { [weak self] id, result in
                await self?.finish(id, result)
            }
        )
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

    /// Asks the host's detail window to show `range`.
    func requestRange(_ range: HistoryRange, host name: String) {
        requestedRanges[name] = range
    }

    /// The range asked for since the window last looked, once.
    func takeRequestedRange(host name: String) -> HistoryRange? {
        requestedRanges.removeValue(forKey: name)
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
        headless = true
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

    // MARK: - Snapshots for the CLI

    /// Answers `fleetbar status` and `fleetbar pick` on the snapshot
    /// socket. The listener costs nothing until a client connects.
    func serveSnapshots(at path: String = SnapshotSocket.defaultPath) {
        guard snapshotServer == nil else { return }
        let logger = logger
        let server = SnapshotServer(path: path, log: { logger.info("\($0, privacy: .public)") }) { [weak self] request in
            guard let self else { return SnapshotFailure(error: "FleetBar is quitting").line.dropLast() }
            return await self.respond(to: request)
        }
        do {
            try server.start()
            snapshotServer = server
        } catch {
            logger.notice("Not serving snapshots on \(path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    func stopServingSnapshots() {
        snapshotServer?.stop()
        snapshotServer = nil
    }

    /// One request's response line, without its newline.
    func respond(to request: SnapshotRequest) async -> Data {
        let maxAge = request.maxAge ?? FleetSnapshot.defaultMaxAge
        let processes = request.processes ?? false
        let snapshot = switch request.request {
        case .snapshot:
            snapshot(hosts: request.hosts, processes: processes, maxAge: maxAge)
        case .refresh:
            await refresh(hosts: request.hosts, processes: processes, maxAge: maxAge, timeout: request.timeout ?? SnapshotRequest.defaultTimeout)
        }
        do {
            return try FleetSnapshot.encoder(pretty: false).encode(snapshot)
        } catch {
            return SnapshotFailure(error: "could not encode the snapshot").line.dropLast()
        }
    }

    /// What the app holds of the hosts named (by name or ssh destination;
    /// nil for all): their latest readings, how old and from where.
    func snapshot(hosts names: [String]?, processes: Bool, maxAge: Double) -> FleetSnapshot {
        let now = Date()
        return FleetSnapshot(
            generatedAt: now,
            appRunning: true,
            maxAgeSeconds: maxAge,
            appVersion: FleetBarVersion.current,
            hosts: selected(names).map { worker in
                var host = FleetSnapshot.Host(
                    entry: worker.host,
                    reading: worker.reading,
                    consecutiveFailures: worker.consecutiveFailures,
                    source: worker.host.isLocal ? .native : (worker.agentStatus?.isInUse == true ? .agent : .machinestatus),
                    now: now,
                    maxAge: maxAge,
                    processes: processes
                )
                host.agent = worker.agentStatus?.snapshot
                if worker.host.isLocal {
                    host.connectivity = FleetSnapshot.Connectivity(
                        path: pathLog.current?.status.rawValue,
                        interface: pathLog.current?.interface?.rawValue,
                        changedAt: pathLog.changedAt,
                        lastRound: worker.lastLink.map { $0 ? "up" : "down" } ?? "unknown"
                    )
                }
                if let recorder = worker.recorder {
                    host.agent?.recorder = recorder.snapshot(now: now)
                }
                if fleetSharing, let companions = worker.companions {
                    host.agent?.cli = companions.cli
                    host.agent?.skill = companions.skill
                    host.agent?.problem = companions.problem
                }
                return host
            }
        )
    }

    /// Runs a round now for each named host whose reading is older than
    /// `maxAge` (or has no processes when they are asked for), at most one
    /// every `RefreshPlan.minimumInterval` per host, waits for them (at
    /// most `timeout`), then gives the snapshot. Paused or not: someone
    /// asked. The hosts' own pace carries on from the end of these rounds.
    func refresh(hosts names: [String]?, processes: Bool, maxAge: Double, timeout: Double) async -> FleetSnapshot {
        let deadline = ContinuousClock.now + .seconds(timeout)
        // Twice at most: a round already running may not list processes.
        for _ in 0 ..< 2 {
            var waiting: [(worker: HostWorker, rounds: Int)] = []
            for worker in selected(names) {
                let decision = RefreshPlan.decide(
                    age: worker.reading.map { Date().timeIntervalSince($0.date) },
                    hasProcesses: worker.reading?.processTable != nil,
                    wantsProcesses: processes,
                    maxAge: maxAge,
                    inFlight: worker.inFlight,
                    sinceRefresh: (processes ? worker.lastProcessRefresh : worker.lastRefresh).map { (ContinuousClock.now - $0).seconds }
                )
                switch decision {
                case .fresh, .tooSoon:
                    continue
                case .wait:
                    waiting.append((worker, worker.counts.rounds))
                case .start:
                    guard !stopped else { continue }
                    let rounds = worker.counts.rounds
                    worker.lastRefresh = .now
                    if processes { worker.lastProcessRefresh = .now }
                    worker.trigger(request(for: worker, processes: popoverOpen || processes))
                    waiting.append((worker, rounds))
                }
            }
            guard !waiting.isEmpty else { break }
            await waitForRounds(waiting, until: deadline)
            guard ContinuousClock.now < deadline else { break }
        }
        return snapshot(hosts: names, processes: processes, maxAge: maxAge)
    }

    private func selected(_ names: [String]?) -> [HostWorker] {
        guard let names else { return workers }
        return workers.filter { worker in names.contains { $0 == worker.host.name || $0 == worker.host.ssh } }
    }

    /// Until each worker has finished a round past `rounds`, or `deadline`.
    private func waitForRounds(_ waiting: [(worker: HostWorker, rounds: Int)], until deadline: ContinuousClock.Instant) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.wakeRoundWaiters()
        }
        defer { timer.cancel() }
        while waiting.contains(where: { entry in entry.worker.counts.rounds <= entry.rounds && workers.contains { $0 === entry.worker } }), ContinuousClock.now < deadline {
            await withCheckedContinuation { roundWaiters.append($0) }
        }
    }

    private func wakeRoundWaiters() {
        guard !roundWaiters.isEmpty else { return }
        let waiters = roundWaiters
        roundWaiters = []
        waiters.forEach { $0.resume() }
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
