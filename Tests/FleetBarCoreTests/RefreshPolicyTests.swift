import FleetBarCore
import Testing

@Suite struct RefreshPolicyTests {
    private func context(open: Bool = false, lowPower: Bool = false, paused: Bool = false, openInterval: Int = 3, closedInterval: Int = 30) -> RefreshContext {
        RefreshContext(popoverOpen: open, lowPowerMode: lowPower, paused: paused, openInterval: openInterval, closedInterval: closedInterval)
    }

    private func delay(_ outcome: RoundOutcome, previous: RoundOutcome? = .status, failures: Int = 0, _ context: RefreshContext) -> Double? {
        RefreshPolicy.delay(after: outcome, previous: previous, consecutiveFailures: failures, context: context)
    }

    @Test func readingsWaitTheOpenIntervalWhileThePopoverIsOpen() {
        #expect(delay(.status, context(open: true)) == 3)
        #expect(delay(.status, context(open: true, openInterval: 10)) == 10)
    }

    @Test func readingsWaitTheClosedIntervalOtherwise() {
        #expect(delay(.status, context()) == 30)
        #expect(delay(.status, context(closedInterval: 300)) == 300)
    }

    @Test func lowPowerModeDoublesBothIntervals() {
        #expect(delay(.status, context(open: true, lowPower: true)) == 6)
        #expect(delay(.status, context(lowPower: true)) == 60)
        #expect(RefreshPolicy.interval(context(lowPower: true, closedInterval: 300)) == 600)
    }

    @Test func aBaselineGetsOneQuickRetry() {
        #expect(delay(.baseline, previous: nil, context()) == 2)
        #expect(delay(.baseline, previous: .empty, context(lowPower: true)) == 2)
        // A second baseline in a row waits the regular interval.
        #expect(delay(.baseline, previous: .baseline, context()) == 30)
        #expect(delay(.baseline, previous: .baseline, context(open: true)) == 3)
    }

    @Test func failuresBackOffExponentiallyFromTheCurrentInterval() {
        let open = context(open: true)
        #expect(delay(.empty, failures: 1, open) == 3)
        #expect(delay(.empty, failures: 2, open) == 6)
        #expect(delay(.empty, failures: 3, open) == 12)
        #expect(delay(.empty, failures: 5, open) == 48)
        let closed = context()
        #expect(delay(.empty, failures: 1, closed) == 30)
        #expect(delay(.empty, failures: 2, closed) == 60)
        #expect(delay(.empty, failures: 4, closed) == 240)
    }

    @Test func backoffIsCappedAtFiveMinutes() {
        #expect(delay(.empty, failures: 6, context()) == 300)
        #expect(delay(.empty, failures: 1_000, context(open: true)) == 300)
    }

    @Test func backoffNeverPollsFasterThanAHealthyHost() {
        // 300 s closed, doubled by Low Power Mode, is already past the cap.
        #expect(delay(.empty, failures: 1, context(lowPower: true, closedInterval: 300)) == 600)
        #expect(delay(.empty, failures: 3, context(lowPower: true, closedInterval: 300)) == 600)
    }

    @Test(arguments: [RoundOutcome.status, .baseline, .empty])
    func nothingIsScheduledWhilePaused(outcome: RoundOutcome) {
        #expect(delay(outcome, failures: 1, context(paused: true)) == nil)
        #expect(delay(outcome, failures: 1, context(open: true, paused: true)) == nil)
    }

    @Test(arguments: [2.0, 3, 30, 300, 600])
    func toleranceIsAtLeastTenPercent(delay: Double) {
        #expect(RefreshPolicy.tolerance(for: delay, popoverOpen: true) >= delay * 0.1)
        #expect(RefreshPolicy.tolerance(for: delay, popoverOpen: false) >= delay * 0.1)
    }

    @Test func storedIntervalsOutsideTheChoicesFallBack() {
        #expect(RefreshPolicy.validated(5, choices: RefreshPolicy.openChoices, fallback: 3) == 5)
        #expect(RefreshPolicy.validated(0, choices: RefreshPolicy.openChoices, fallback: 3) == 3)
        #expect(RefreshPolicy.validated(7, choices: RefreshPolicy.closedChoices, fallback: 30) == 30)
        #expect(RefreshPolicy.openChoices == [2, 3, 5, 10])
        #expect(RefreshPolicy.closedChoices == [15, 30, 60, 120, 300])
    }
}
