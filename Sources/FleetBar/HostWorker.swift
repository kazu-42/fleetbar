import Foundation
import FleetBarCore

/// What one host card shows. Published to the popover only while it is
/// open, so nothing is laid out or drawn for a closed popover.
struct HostCard: Identifiable, Equatable {
    var host: HostEntry
    var reading: HostReading?
    /// CPU percent of the last rounds, oldest first.
    var cpuHistory: [Double]
    /// Down and up of the last rounds, oldest first, in bytes per second.
    var networkHistory: [NetworkPoint]
    /// Read and write of the last rounds, oldest first; nil where a round
    /// did not read the disks.
    var diskHistory: [DiskPoint] = []
    /// The connection of the last rounds, oldest first: whether a server
    /// answered, or This Mac's way out (`LocalLink`).
    var connectivity: [ConnectivityCell]
    var consecutiveFailures: Int
    /// When the last round ended, whatever came of it.
    var lastAttempt: Date?
    /// A server's agent; nil for This Mac.
    var agentStatus: AgentStatus?
    /// fleetbar for the server's own agents; nil until checked.
    var companions: AgentCompanions?
    /// The server's recorder, once its sampler checked it.
    var recorder: RecorderState?

    var id: String { host.name }
}

struct NetworkPoint: Equatable {
    var receive: Double
    var transmit: Double
}

struct DiskPoint: Equatable {
    var read: Double?
    var write: Double?
}

/// What a host's detail window shows. Published only while one of its
/// windows is on screen.
struct HostDetail {
    var host: HostEntry
    var reading: HostReading?
    var history: HostHistory
    var consecutiveFailures: Int
    var lastAttempt: Date?
    /// Seconds the last round took.
    var lastRoundTrip: Double?
    /// A server's agent; nil for This Mac.
    var agentStatus: AgentStatus?
    /// This Mac's network path and its latest changes; nil for a server.
    var pathLog: PathLog?
}

/// One host's sampling loop and its pacing state. The loop itself runs off
/// the main actor and owns the sampler; this object only starts rounds
/// and keeps what they returned.
@MainActor
final class HostWorker {
    /// Rounds the card's sparklines show.
    nonisolated static let historyLength = 40
    /// Rounds the card's connectivity grid shows.
    nonisolated static let connectivityLength = 90

    let id: UUID
    let host: HostEntry
    private let triggers: AsyncStream<RoundRequest>.Continuation
    private let loop: Task<Void, Never>

    /// The sleeping task that starts the next round.
    var timer: Task<Void, Never>?
    /// The detail windows of this host now on screen (window numbers).
    var visibleDetailWindows: Set<Int> = []
    private(set) var inFlight = false
    private(set) var lastFinished: ContinuousClock.Instant?
    /// When a `refresh` from the CLI last started a round here, and one
    /// that listed processes: a request for processes is spaced out only
    /// from rounds that read them.
    var lastRefresh: ContinuousClock.Instant?
    var lastProcessRefresh: ContinuousClock.Instant?
    private(set) var lastOutcome: RoundOutcome?
    private(set) var previousOutcome: RoundOutcome?
    private(set) var consecutiveFailures = 0
    private(set) var reading: HostReading?
    private(set) var history = HostHistory()
    private(set) var lastAttempt: Date?
    private(set) var lastRoundTrip: Double?
    private(set) var agentStatus: AgentStatus?
    /// fleetbar for the server's own agents, once its sampler checked it.
    private(set) var companions: AgentCompanions?
    /// The server's recorder, once its sampler checked it.
    private(set) var recorder: RecorderState?
    /// This Mac's network path and its latest changes, kept by the model;
    /// nil for a server.
    var pathLog: PathLog?
    /// This Mac's way out in its latest round.
    private(set) var lastLink: Bool?
    /// The app paused (asleep, displays asleep, the session away) since the
    /// last round: the next one is not taken for the previous one's
    /// successor in the history (no spacing), so the pause is a gap.
    var historyBreak = false
    /// The history on disk has been read back (or there is none to read):
    /// only then is a server's recorder asked for what FleetBar missed, so
    /// its buckets never take the place of FleetBar's own still on disk.
    var historyReady = false
    /// The server agent's stream, for the fleet line that answers its
    /// refresh between rounds.
    let link: AgentLink
    /// When the server last had a refresh of its own run, and the latest
    /// of its refresh events a fleet line answered.
    var lastRemoteRefresh: ContinuousClock.Instant?
    var answeredRefresh: Int?
    /// Rounds finished, readings among them and empty ones, for `--bench`.
    private(set) var counts = RoundCounts()

    struct RoundCounts: Equatable {
        var rounds = 0
        var readings = 0
        var failures = 0
    }

    var detailVisible: Bool { !visibleDetailWindows.isEmpty }

    init(host: HostEntry, controlDirectory: URL?, agents: AgentBundle?, events: (@Sendable (UUID, AgentEvent) -> Void)? = nil, deliver: @escaping @Sendable (UUID, RoundReport) async -> Void) {
        let id = UUID()
        self.id = id
        self.host = host
        let link = AgentLink()
        self.link = link
        var forward: (@Sendable (AgentEvent) -> Void)?
        if let events {
            forward = { @Sendable event in events(id, event) }
        }
        let forwardEvents = forward
        agentStatus = host.isLocal ? nil : (agents == nil ? .off : .checking)
        // One pending trigger is enough: a trigger that arrives while a
        // round runs must not queue a second round behind it.
        let (stream, continuation) = AsyncStream<RoundRequest>.makeStream(bufferingPolicy: .bufferingNewest(1))
        triggers = continuation
        loop = Task.detached(priority: .utility) {
            await runHostLoop(
                sampler: { HostSamplers.make(for: host, controlDirectory: controlDirectory, agents: agents, link: link, events: forwardEvents) },
                triggers: stream
            ) { report in
                await deliver(id, report)
            }
        }
    }

    /// Starts a round now. The caller checks `inFlight` first.
    func trigger(_ request: RoundRequest) {
        cancelTimer()
        inFlight = true
        triggers.yield(request)
    }

    func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    func stop() {
        cancelTimer()
        triggers.finish()
        loop.cancel()
    }

    /// Ends the loop after its running round, then waits for the sampler to
    /// close what it keeps open (an agent's ssh), so `--bench` counts it.
    func finish() async {
        cancelTimer()
        triggers.finish()
        await loop.value
    }

    /// Where this host's history is kept on disk: its ssh destination.
    var historyKey: String { HistoryStore.key(for: host) }

    /// Keeps the round; returns the history buckets it closed, to write.
    @discardableResult
    func record(_ report: RoundReport, link: Bool? = nil) -> [HistoryBucket] {
        inFlight = false
        lastFinished = .now
        lastAttempt = Date()
        lastRoundTrip = report.duration
        if let status = report.agentStatus { agentStatus = status }
        if let companions = report.companions { self.companions = companions }
        if let recorder = report.recorder { self.recorder = recorder }
        previousOutcome = lastOutcome
        lastOutcome = report.result.outcome
        counts.rounds += 1
        let closed = history.record(report, continuous: !historyBreak, link: link)
        historyBreak = false
        if host.isLocal { lastLink = link }
        switch report.result {
        case let .reading(reading):
            counts.readings += 1
            consecutiveFailures = 0
            self.reading = reading
        case .baseline:
            // The host answered; the rates follow in the quick retry.
            consecutiveFailures = 0
        case .empty:
            counts.failures += 1
            consecutiveFailures += 1
        }
        return closed
    }

    /// The history read back from disk at launch.
    func loadHistory(_ buckets: [HistoryBucket]) {
        history.load(buckets)
    }

    /// The history of the worker this one replaces (the same host renamed).
    func adoptHistory(_ history: HostHistory) {
        self.history = history
    }

    /// Buckets a server's recorder kept while FleetBar did not read it;
    /// returns the ones taken, to write.
    func backfillHistory(_ buckets: [HistoryBucket]) -> [HistoryBucket] {
        history.backfill(buckets)
    }

    /// Where a server's recorder is asked to start: after the newest of its
    /// buckets FleetBar has, or a week back. nil until the history on disk
    /// is read, so its buckets are not fetched twice.
    var historySince: Date? {
        historyReady ? history.recordedSince(now: Date()) : nil
    }

    func resetCounts() {
        counts = RoundCounts()
    }

    var card: HostCard {
        let recent = history.samples.suffix(Self.historyLength * 2).filter { $0.cpu != nil }.suffix(Self.historyLength)
        return HostCard(
            host: host,
            reading: reading,
            cpuHistory: recent.compactMap(\.cpu),
            networkHistory: recent.map { NetworkPoint(receive: $0.receive ?? 0, transmit: $0.transmit ?? 0) },
            diskHistory: recent.map { DiskPoint(read: $0.diskRead, write: $0.diskWrite) },
            connectivity: connectivity,
            consecutiveFailures: consecutiveFailures,
            lastAttempt: lastAttempt,
            agentStatus: agentStatus,
            companions: companions,
            recorder: recorder
        )
    }

    /// The card's cells: a server's answers, This Mac's way out.
    private var connectivity: [ConnectivityCell] {
        let recent = history.samples.suffix(Self.connectivityLength)
        return host.isLocal
            ? ConnectivityGrid.cells(links: recent.map(\.link), count: Self.connectivityLength)
            : ConnectivityGrid.cells(recent.map(\.answered), count: Self.connectivityLength)
    }

    var detail: HostDetail {
        HostDetail(
            host: host,
            reading: reading,
            history: history,
            consecutiveFailures: consecutiveFailures,
            lastAttempt: lastAttempt,
            lastRoundTrip: lastRoundTrip,
            agentStatus: agentStatus,
            pathLog: pathLog
        )
    }

    /// A server's latest round, for This Mac's way out (`LocalLink`).
    var evidence: LocalLink.Evidence? {
        guard let lastOutcome, let lastAttempt else { return nil }
        return LocalLink.Evidence(answered: lastOutcome != .empty, finished: lastAttempt)
    }

    var iconInput: MenuBarIcon.HostInput {
        MenuBarIcon.HostInput(cpuPercent: reading?.cpuPercent, consecutiveFailures: consecutiveFailures)
    }
}
