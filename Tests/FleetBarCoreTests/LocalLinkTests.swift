@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import Testing

/// This Mac's connection history: the verdict of each round, the path's
/// changes, the cells, and history written before it existed.
@Suite struct LocalLinkTests {
    /// 2026-12-01 12:00:00 UTC, a whole ten minutes.
    static let noon = Date(timeIntervalSince1970: 1_796_126_400)
    static let wifi = PathState(status: .satisfied, interface: .wifi)
    static let none = PathState(status: .unsatisfied, interface: nil)

    static func server(_ answered: Bool, _ seconds: Double) -> LocalLink.Evidence {
        LocalLink.Evidence(answered: answered, finished: noon.addingTimeInterval(seconds))
    }

    // MARK: The cell rule

    @Test func upWhenThePathIsThereAndAServerAnswered() {
        let verdict = LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: [Self.server(true, 10), Self.server(false, 12)], since: Self.noon)
        #expect(verdict == true)
    }

    @Test func downWhenThePathIsThereButNoServerAnswered() {
        let verdict = LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: [Self.server(false, 10), Self.server(false, 12)], since: Self.noon)
        #expect(verdict == false)
    }

    @Test func downWithoutAPathOrWithOneThatDroppedSinceTheRoundBefore() {
        // Unsatisfied, or waiting for a connection: down, whatever the servers said.
        #expect(LocalLink.verdict(path: Self.none, droppedSinceLastRound: false, servers: [Self.server(true, 10)], since: Self.noon) == false)
        let waiting = PathState(status: .requiresConnection, interface: .other)
        #expect(LocalLink.verdict(path: waiting, droppedSinceLastRound: false, servers: [Self.server(true, 10)], since: Self.noon) == false)
        // Wi-Fi went away for a moment between two rounds: that round is down.
        #expect(LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: true, servers: [Self.server(true, 10)], since: Self.noon) == false)
    }

    @Test func noDataBeforeThePathIsKnownOrBeforeAServerRoundSinceTheResume() {
        // macOS has not reported a path yet.
        #expect(LocalLink.verdict(path: nil, droppedSinceLastRound: false, servers: [Self.server(true, 10)], since: Self.noon) == nil)
        // Just woken (or the path just changed): the servers' rounds from
        // before tell nothing about now, and none has finished since.
        let since = Self.noon.addingTimeInterval(60)
        #expect(LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: [Self.server(true, 10), nil], since: since) == nil)
        // A server that never finished a round counts as none.
        #expect(LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: [nil, Self.server(true, 70)], since: since) == true)
    }

    @Test func everyServerDownAtOnceReadsAsDownTooAndNoServersLeaveThePathAlone() {
        // The known weakness: This Mac cannot tell its line from the servers'.
        let allDown = [Self.server(false, 10), Self.server(false, 11), Self.server(false, 12)]
        #expect(LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: allDown, since: Self.noon) == false)
        // No server to get out to: the path decides.
        #expect(LocalLink.verdict(path: Self.wifi, droppedSinceLastRound: false, servers: [], since: Self.noon) == true)
        #expect(LocalLink.verdict(path: Self.none, droppedSinceLastRound: false, servers: [], since: Self.noon) == false)
    }

    // MARK: The path's changes

    @Test func theLogKeepsEachChangeFromAndToAndNotTheSameStateTwice() throws {
        var log = PathLog()
        #expect(log.current == nil && log.changedAt == nil)
        let learned = log.record(Self.wifi, at: Self.noon)
        let first = try #require(learned)
        #expect(first.from == nil && first.to == Self.wifi)
        // The same path told again is no change.
        let again = log.record(Self.wifi, at: Self.noon.addingTimeInterval(5))
        #expect(again == nil)
        let dropped = log.record(Self.none, at: Self.noon.addingTimeInterval(65))
        let drop = try #require(dropped)
        #expect(drop.from == Self.wifi && drop.to == Self.none)
        let wired = PathState(status: .satisfied, interface: .wiredEthernet)
        // A switch of interface with the path kept is a change too.
        _ = log.record(Self.wifi, at: Self.noon.addingTimeInterval(80))
        let switched = log.record(wired, at: Self.noon.addingTimeInterval(90))
        let change = try #require(switched)
        #expect(change.from == Self.wifi && change.to == wired)
        #expect(log.changes.map(\.date.timeIntervalSince1970) == [0, 65, 80, 90].map { Self.noon.timeIntervalSince1970 + $0 })
        #expect(log.current == wired)
        #expect(log.changedAt == Self.noon.addingTimeInterval(90))
    }

    @Test func theLogKeepsTheLatestTwentyAndNothingOlderThanADayButTheCurrent() {
        var log = PathLog()
        for index in 0 ..< 30 {
            _ = log.record(index.isMultiple(of: 2) ? Self.wifi : Self.none, at: Self.noon.addingTimeInterval(Double(index) * 60))
        }
        #expect(log.changes.count == PathLog.limit)
        #expect(log.changes.first?.date == Self.noon.addingTimeInterval(10 * 60))
        // Two days of quiet, then one change: the old ones go, the current
        // one stays.
        var quiet = PathLog()
        _ = quiet.record(Self.wifi, at: Self.noon)
        _ = quiet.record(Self.none, at: Self.noon.addingTimeInterval(60))
        _ = quiet.record(Self.wifi, at: Self.noon.addingTimeInterval(2 * 86_400))
        #expect(quiet.changes.map(\.to) == [Self.wifi])
    }

    // MARK: The cells

    @Test func thePopoversCellsFollowEachRoundsVerdict() {
        let cells = ConnectivityGrid.cells(links: [true, false, nil, true], count: 6)
        #expect(cells == [.none, .none, .answered, .failed, .none, .answered])
    }

    @Test func theDetailCellsFollowTheVerdictsAndLeaveGapsGrey() {
        func round(_ seconds: Double, _ link: Bool?) -> HistorySample {
            var sample = HistorySample(date: Self.noon.addingTimeInterval(seconds), answered: true, roundTrip: 0.01)
            sample.link = link
            return sample
        }
        // Four cells of 30 s: up, down (one of two), no verdict, nothing (asleep).
        let samples = [round(5, true), round(35, true), round(50, false), round(65, nil)]
        let span = Self.noon ... Self.noon.addingTimeInterval(120)
        #expect(ConnectivityGrid.buckets(samples, span: span, count: 4, local: true) == [.answered, .failed, .none, .none])
        // A server's cells still follow whether it answered.
        #expect(ConnectivityGrid.buckets(samples, span: span, count: 4) == [.answered, .answered, .answered, .none])
    }

    @Test func theLongRangesCellsFollowTheBucketsLeast() {
        var history = HostHistory()
        func round(_ seconds: Double, link: Bool?) {
            let date = Self.noon.addingTimeInterval(seconds)
            let reading = HistoryTierTests.reading(cpu: 10, at: date)
            history.record(RoundReport(result: .reading(reading), started: date, duration: 0.01), link: link)
        }
        // 12:00 up twice, 12:01 up then down, 12:02 no verdict, 12:03 none (asleep), 12:04 up.
        round(0, link: true)
        round(30, link: true)
        round(60, link: true)
        round(90, link: false)
        round(150, link: nil)
        round(240, link: true)
        round(300, link: true)
        let buckets = history.buckets(.minute, seconds: 300, now: Self.noon.addingTimeInterval(300))
        let cells = ConnectivityGrid.cells(buckets, span: Self.noon ... Self.noon.addingTimeInterval(300), count: 5, local: true)
        #expect(cells == [.answered, .failed, .none, .none, .answered])
        // In the bucket: the least is 0 where a round was down.
        #expect(buckets.first { $0.start == Self.noon.addingTimeInterval(60) }?[.link]?.min == 0)
    }

    // MARK: History from before

    @Test func historyWrittenBeforeTheVerdictsStillLoadsWithItsCellsGrey() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-old-history-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // A line of the first history files (no spacing, no verdict), one
        // with the spacing, and one of today's with the verdict.
        let start = Int(Self.noon.timeIntervalSince1970)
        let lines = [
            "\(start)\tf\t2\t2\tcpu=11.46,10,12.9,2\tl1=3.49,3.49,3.49,2\tmu=5.0455e10,5.0455e10,5.0455e10,2\trt=6.3917e-4,6.3917e-4,6.3917e-4,2",
            "\(start + 60)\tf\t2\t2\tcpu=20,20,20,2\tiv=30,30,30,2",
            "\(start + 120)\tf\t2\t2\tcpu=30,30,30,2\tiv=30,30,30,2\tln=0.5,0,1,2",
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: directory + "/" + HistoryFiles.fileName(tier: .minute, day: HistoryFiles.day(of: Self.noon))))
        let buckets = HistoryFiles(directory: directory).read(.minute, since: .distantPast)
        #expect(buckets.count == 3)
        #expect(buckets.map { $0[.cpu]?.mean } == [11.46, 20, 30])
        var history = HostHistory()
        history.load(buckets)
        let loaded = history.buckets(.minute, seconds: 180, now: Self.noon.addingTimeInterval(180))
        #expect(loaded.count == 3)
        let cells = ConnectivityGrid.cells(loaded, span: Self.noon ... Self.noon.addingTimeInterval(180), count: 3, local: true)
        #expect(cells == [.none, .none, .failed])
        // And a line with the verdict reads back as written.
        #expect(buckets.last?[.link] == SeriesStat(mean: 0.5, min: 0, max: 1, count: 2))
    }
}
