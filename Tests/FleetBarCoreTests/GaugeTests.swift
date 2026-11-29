import FleetBarCore
import Foundation
import Testing

@Suite struct GaugeTests {
    @Test func ringPartsFollowEachOtherClockwiseFromTheTop() {
        // System 12 %, user 13 %: then idle in grey.
        let arcs = RingGeometry.arcs([0.12, 0.13])
        #expect(arcs.count == 3)
        #expect(arcs[0] == RingArc(start: 0, end: 0.12, part: 0))
        #expect(abs(arcs[1].start - 0.12) < 1e-12 && abs(arcs[1].end - 0.25) < 1e-12 && arcs[1].part == 1)
        #expect(abs(arcs[2].start - 0.25) < 1e-12 && arcs[2].end == 1 && arcs[2].part == nil)
        #expect(abs(RingGeometry.total([0.12, 0.13]) - 0.25) < 1e-12)
    }

    @Test func ringPartsNeverOverrunTheRing() {
        // Rounding in a breakdown can add up to a little more than a whole.
        let arcs = RingGeometry.arcs([0.7, 0.4, 0.2])
        #expect(arcs == [RingArc(start: 0, end: 0.7, part: 0), RingArc(start: 0.7, end: 1, part: 1)])
        #expect(RingGeometry.total([0.7, 0.4, 0.2]) == 1)
    }

    @Test func emptyAndBrokenPartsDrawOnlyTheRemainder() {
        #expect(RingGeometry.arcs([]) == [RingArc(start: 0, end: 1, part: nil)])
        #expect(RingGeometry.arcs([0, -0.2, .nan, .infinity]) == [RingArc(start: 0, end: 1, part: nil)])
        // A zero part in the middle keeps the next part's index.
        #expect(RingGeometry.arcs([0.5, 0, 0.5]) == [RingArc(start: 0, end: 0.5, part: 0), RingArc(start: 0.5, end: 1, part: 2)])
        #expect(RingGeometry.total([.nan, 0.3]) == 0.3)
    }

    @Test func theHalfGaugeLeavesGapsAndPointsAtTheActiveSegment() {
        let spans = HalfGaugeGeometry.spans([1, 1, 1])
        #expect(spans.count == 3)
        let width = (1 - 2 * HalfGaugeGeometry.gap) / 3
        #expect(spans[0].lowerBound == 0)
        #expect(abs(spans[0].upperBound - width) < 1e-12)
        #expect(abs(spans[1].lowerBound - (width + HalfGaugeGeometry.gap)) < 1e-12)
        #expect(abs(spans[2].upperBound - 1) < 1e-12)
        // Normal, warning, critical: the needle sits in the middle of each.
        #expect(abs((HalfGaugeGeometry.needle([1, 1, 1], active: 1) ?? 0) - 0.5) < 1e-12)
        #expect(abs((HalfGaugeGeometry.needle([1, 1, 1], active: 0) ?? 0) - width / 2) < 1e-12)
        #expect(HalfGaugeGeometry.needle([1, 1, 1], active: 3) == nil)
        #expect(HalfGaugeGeometry.needle([1, 1, 1], active: nil) == nil)
        #expect(HalfGaugeGeometry.spans([0, 0]).isEmpty)
    }

    @Test func eachHalfOfAMirroredChartHasItsOwnRoundBound() {
        // Upload peaks at 240 KB/s, download at 4.7 MB/s.
        let scale = MirroredScale(upper: [10_000, 240_000, 80_000], lower: [1_000_000, 4_700_000])
        #expect(scale.upper.upperBound == 500_000)
        #expect(scale.upper.upperLabel == "500 KB/s")
        #expect(scale.lower.upperBound == 5_000_000)
        #expect(scale.lower.upperLabel == "5 MB/s")
        #expect(scale.upperFraction(250_000) == 0.5)
        #expect(scale.lowerFraction(5_000_000) == 1)
        // Past the bound (a later point) and broken values stay inside.
        #expect(scale.lowerFraction(9_000_000) == 1)
        #expect(scale.upperFraction(-5) == 0)
        #expect(scale.upperFraction(.nan) == 0)
    }

    @Test func anIdleMirroredChartStillHasABound() {
        let scale = MirroredScale(upper: [], lower: [0, 0])
        #expect(scale.upper.upperLabel == "1 KB/s")
        #expect(scale.lower.upperLabel == "1 KB/s")
        #expect(scale.lowerFraction(0) == 0)
    }

    @Test func theConnectivityGridEndsWithTheNewestRound() {
        let cells = ConnectivityGrid.cells([true, false, true], count: 5)
        #expect(cells == [.none, .none, .answered, .failed, .answered])
        let full = ConnectivityGrid.cells(Array(repeating: true, count: 100) + [false], count: 90)
        #expect(full.count == 90)
        #expect(full.last == .failed)
        #expect(full.dropLast().allSatisfy { $0 == .answered })
        #expect(ConnectivityGrid.cells([true], count: 0).isEmpty)
    }

    @Test func aBucketWithOneFailedRoundIsFailed() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let span = start ... start.addingTimeInterval(60)
        func sample(_ offset: Double, _ answered: Bool) -> HistorySample {
            HistorySample(date: start.addingTimeInterval(offset), answered: answered, roundTrip: 0.1)
        }
        let samples = [
            sample(-5, false), // before the span: left out
            sample(1, true), sample(4, false), sample(7, true), // first bucket
            sample(16, true), // second
            // third has none
            sample(60, true), // the end of the span belongs to the last bucket
        ]
        let cells = ConnectivityGrid.buckets(samples, span: span, count: 4)
        #expect(cells == [.failed, .answered, .none, .answered])
        #expect(ConnectivityGrid.buckets(samples, span: start ... start, count: 3) == [.none, .none, .none])
    }
}
