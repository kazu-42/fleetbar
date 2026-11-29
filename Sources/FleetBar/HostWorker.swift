import Foundation
import FleetBarCore

/// What one host card shows. Published to the popover only while it is
/// open, so nothing is laid out or drawn for a closed popover.
struct HostCard: Identifiable, Equatable {
    var host: HostEntry
    var reading: HostReading?
    /// CPU percent of the last rounds, oldest first.
    var cpuHistory: [Double]
    var consecutiveFailures: Int
    /// When the last round ended, whatever came of it.
    var lastAttempt: Date?

    var id: String { host.name }
}

/// One host's sampling loop and its pacing state. The loop itself runs off
/// the main actor and owns the sampler; this object only starts rounds
/// and keeps what they returned.
@MainActor
final class HostWorker {
    static let historyLength = 40

    let id: UUID
    let host: HostEntry
    private let triggers: AsyncStream<RoundRequest>.Continuation
    private let loop: Task<Void, Never>

    /// The sleeping task that starts the next round.
    var timer: Task<Void, Never>?
    private(set) var inFlight = false
    private(set) var lastFinished: ContinuousClock.Instant?
    private(set) var lastOutcome: RoundOutcome?
    private(set) var previousOutcome: RoundOutcome?
    private(set) var consecutiveFailures = 0
    private(set) var reading: HostReading?
    private(set) var cpuHistory: [Double] = []
    private(set) var lastAttempt: Date?
    /// Rounds finished, readings among them and empty ones, for `--bench`.
    private(set) var counts = RoundCounts()

    struct RoundCounts: Equatable {
        var rounds = 0
        var readings = 0
        var failures = 0
    }

    init(host: HostEntry, controlDirectory: URL?, deliver: @escaping @Sendable (UUID, RoundResult) async -> Void) {
        let id = UUID()
        self.id = id
        self.host = host
        // One pending trigger is enough: a trigger that arrives while a
        // round runs must not queue a second round behind it.
        let (stream, continuation) = AsyncStream<RoundRequest>.makeStream(bufferingPolicy: .bufferingNewest(1))
        triggers = continuation
        loop = Task.detached(priority: .utility) {
            await runHostLoop(
                sampler: { HostSamplers.make(for: host, controlDirectory: controlDirectory) },
                triggers: stream
            ) { result in
                await deliver(id, result)
            }
        }
    }

    /// Starts a round now; `processes` while the popover shows them. The
    /// caller checks `inFlight` first.
    func trigger(processes: Bool) {
        cancelTimer()
        inFlight = true
        triggers.yield(RoundRequest(processes: processes))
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

    func record(_ result: RoundResult) {
        inFlight = false
        lastFinished = .now
        lastAttempt = Date()
        previousOutcome = lastOutcome
        lastOutcome = result.outcome
        counts.rounds += 1
        switch result {
        case let .reading(reading):
            counts.readings += 1
            consecutiveFailures = 0
            self.reading = reading
            cpuHistory.append(reading.cpuPercent)
            if cpuHistory.count > Self.historyLength {
                cpuHistory.removeFirst(cpuHistory.count - Self.historyLength)
            }
        case .baseline:
            // The host answered; the rates follow in the quick retry.
            consecutiveFailures = 0
        case .empty:
            counts.failures += 1
            consecutiveFailures += 1
        }
    }

    func resetCounts() {
        counts = RoundCounts()
    }

    var card: HostCard {
        HostCard(
            host: host,
            reading: reading,
            cpuHistory: cpuHistory,
            consecutiveFailures: consecutiveFailures,
            lastAttempt: lastAttempt
        )
    }

    var iconInput: MenuBarIcon.HostInput {
        MenuBarIcon.HostInput(cpuPercent: reading?.cpuPercent, consecutiveFailures: consecutiveFailures)
    }
}
