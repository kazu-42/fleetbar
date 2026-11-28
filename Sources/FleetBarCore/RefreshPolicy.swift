import Foundation

/// What came of one round on one host.
public enum RoundOutcome: Sendable, Equatable {
    /// A complete reading.
    case status
    /// The first counters of a connection; rates need a second round.
    case baseline
    /// Nothing came back: the host is unreachable or the command failed.
    case empty
}

/// Everything outside a host that decides how often it is sampled.
public struct RefreshContext: Sendable, Equatable {
    public var popoverOpen: Bool
    public var lowPowerMode: Bool
    /// Displays asleep, the session switched away, or the Mac asleep.
    public var paused: Bool
    /// Seconds between rounds while the popover is open.
    public var openInterval: Int
    /// Seconds between rounds while only the icon needs to stay current.
    public var closedInterval: Int

    public init(popoverOpen: Bool, lowPowerMode: Bool, paused: Bool, openInterval: Int, closedInterval: Int) {
        self.popoverOpen = popoverOpen
        self.lowPowerMode = lowPowerMode
        self.paused = paused
        self.openInterval = openInterval
        self.closedInterval = closedInterval
    }
}

/// The power design in one place: fast rounds only while someone is
/// looking, slow ones for the icon, none while nobody can see the screen,
/// and fewer for hosts that do not answer.
public enum RefreshPolicy {
    public static let openChoices = [2, 3, 5, 10]
    public static let closedChoices = [15, 30, 60, 120, 300]
    public static let defaultOpenInterval = 3
    public static let defaultClosedInterval = 30
    /// A baseline round has no rates yet; the next one comes this soon.
    public static let quickRetry: Double = 2
    /// The longest an unreachable host waits between attempts, unless the
    /// regular interval is longer still.
    public static let backoffCap: Double = 300

    /// Seconds between rounds for a healthy host. Low Power Mode doubles it.
    public static func interval(_ context: RefreshContext) -> Double {
        let seconds = context.popoverOpen ? context.openInterval : context.closedInterval
        return Double(seconds) * (context.lowPowerMode ? 2 : 1)
    }

    /// Seconds from the end of a round to the start of the host's next one;
    /// nil while paused, when no round is scheduled at all.
    ///
    /// - A reading waits the regular interval.
    /// - A baseline gets one quick retry; a second baseline in a row waits
    ///   the regular interval.
    /// - Each failure in a row doubles the wait, starting from the regular
    ///   interval, up to `backoffCap`.
    public static func delay(
        after outcome: RoundOutcome,
        previous: RoundOutcome?,
        consecutiveFailures: Int,
        context: RefreshContext
    ) -> Double? {
        guard !context.paused else { return nil }
        let base = interval(context)
        switch outcome {
        case .status:
            return base
        case .baseline:
            return previous == .baseline ? base : min(quickRetry, base)
        case .empty:
            let doublings = min(max(0, consecutiveFailures - 1), 16)
            return min(base * pow(2, Double(doublings)), max(backoffCap, base))
        }
    }

    /// How late the system may fire a wake-up so it can coalesce it with
    /// others: 10% of the delay while the popover is open, 20% otherwise.
    public static func tolerance(for delay: Double, popoverOpen: Bool) -> Double {
        delay * (popoverOpen ? 0.1 : 0.2)
    }

    /// A stored interval, or the default when it is not one of the choices.
    public static func validated(_ seconds: Int, choices: [Int], fallback: Int) -> Int {
        choices.contains(seconds) ? seconds : fallback
    }
}
