@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import Testing

/// The history behind the long ranges: buckets, tiers, gaps, the files and
/// backfill.
@Suite struct HistoryTierTests {
    /// 2026-12-01 12:00:00 UTC, a whole ten minutes.
    static let noon = Date(timeIntervalSince1970: 1_796_126_400)

    static func reading(cpu: Double, at date: Date) -> HostReading {
        HostReading(
            hostname: "h", release: "r", kernel: "Linux", uptimeSeconds: 1, cpuPercent: cpu, cores: 2,
            load1: 1, load5: 1, load15: 1, memoryUsedBytes: 1, memoryTotalBytes: 2, swapUsedBytes: 0, swapTotalBytes: 0,
            disks: [], receiveBytesPerSecond: 0, transmitBytesPerSecond: 0, topProcesses: [], date: date
        )
    }

    static func values(cpu: Double, load: Double = 1) -> [(HistorySeries, Double)] {
        [(.cpu, cpu), (.load1, load), (.memoryUsed, 8e9)]
    }

    // MARK: Buckets

    @Test func roundsFallInTheirMinuteAndABucketClosesOnTheFirstRoundAfterIt() {
        var track = BucketTrack(tier: .minute)
        #expect(track.add(date: Self.noon, answered: true, values: Self.values(cpu: 10)).isEmpty)
        #expect(track.add(date: Self.noon.addingTimeInterval(30), answered: true, values: Self.values(cpu: 30)).isEmpty)
        // The last instant of the minute still belongs to it.
        #expect(track.add(date: Self.noon.addingTimeInterval(59.999), answered: false, values: []).isEmpty)
        #expect(track.closed.isEmpty)
        // The next minute's first round closes it, and hands it over.
        let closed = track.add(date: Self.noon.addingTimeInterval(60), answered: true, values: Self.values(cpu: 50, load: 3))
        #expect(closed.count == 1)
        let bucket = try! #require(closed.first)
        #expect(bucket.start == Self.noon && bucket.end == Self.noon.addingTimeInterval(60))
        #expect(bucket.rounds == 3 && bucket.answered == 2)
        let cpu = try! #require(bucket[.cpu])
        #expect(cpu.mean == 20 && cpu.min == 10 && cpu.max == 30 && cpu.count == 2)
        #expect(bucket[.gpu] == nil)
        #expect(track.closed == [bucket])
        #expect(track.open?.start == Self.noon.addingTimeInterval(60))
        // A gap of minutes: the open bucket closes, the next opens where the round is.
        let later = track.add(date: Self.noon.addingTimeInterval(600), answered: true, values: Self.values(cpu: 5))
        #expect(later.map(\.start) == [Self.noon.addingTimeInterval(60)])
        #expect(track.open?.start == Self.noon.addingTimeInterval(600))
    }

    @Test func tenMinuteBucketsAreWholeTenMinutesAndKeepAWeek() {
        var track = BucketTrack(tier: .tenMinutes)
        _ = track.add(date: Self.noon.addingTimeInterval(599), answered: true, values: Self.values(cpu: 1))
        #expect(track.open?.start == Self.noon)
        _ = track.add(date: Self.noon.addingTimeInterval(600), answered: true, values: Self.values(cpu: 1))
        #expect(track.closed.map(\.start) == [Self.noon])
        // Eight days on, the first bucket is older than a week and goes.
        _ = track.add(date: Self.noon.addingTimeInterval(8 * 86_400), answered: true, values: Self.values(cpu: 1))
        _ = track.add(date: Self.noon.addingTimeInterval(8 * 86_400 + 600), answered: true, values: Self.values(cpu: 1))
        #expect(!track.closed.contains { $0.start == Self.noon })
    }

    @Test func statsMergeAsOneBucket() {
        var a = SeriesStat(2)
        a.add(4)
        var b = SeriesStat(10)
        b.merge(a)
        #expect(b.mean == Float(16) / 3 && b.min == 2 && b.max == 10 && b.count == 3)
        b.merge(.empty)
        #expect(b.count == 3)
        var empty = SeriesStat.empty
        empty.merge(a)
        #expect(empty == a)
    }

    @Test func eachRangeDrawsItsTier() {
        #expect(HistoryRange.allCases.map(\.label) == ["5分", "15分", "1時間", "24時間", "7日"])
        #expect(HistoryRange.allCases.map(\.tier) == [nil, nil, nil, .minute, .tenMinutes])
        #expect(HistoryRange.allCases.map(\.hasProcessSamples) == [true, true, true, false, false])
        // A host's rounds fill both tiers; a range reads its own.
        var history = HostHistory()
        for minute in 0 ..< 30 {
            _ = history.record(RoundReport(result: .reading(Self.reading(cpu: Double(minute), at: Self.noon.addingTimeInterval(Double(minute) * 60))), started: Self.noon, duration: 0.01))
        }
        let now = Self.noon.addingTimeInterval(29 * 60 + 30)
        #expect(history.buckets(.minute, seconds: HistoryRange.day.seconds, now: now).count == 30)
        #expect(history.buckets(.tenMinutes, seconds: HistoryRange.week.seconds, now: now).count == 3)
        #expect(history.latestRound(.tenMinutes) == Self.noon.addingTimeInterval(1_800))
    }

    // MARK: Gaps

    @Test func linesBreakAtMissingBucketsAndGapsAreWhereNothingIs() {
        func bucket(_ minute: Double, cpu: Double?) -> HistoryBucket {
            var bucket = HistoryBucket(start: Self.noon.addingTimeInterval(minute * 60), tier: .minute)
            bucket.add(answered: cpu != nil, values: cpu.map { [(.cpu, $0)] } ?? [])
            return bucket
        }
        // 12:00-12:02 read, 12:03 missing (asleep), 12:04 unreachable, 12:05-12:06 read.
        let buckets = [bucket(0, cpu: 1), bucket(1, cpu: 2), bucket(2, cpu: 3), bucket(4, cpu: nil), bucket(5, cpu: 4), bucket(6, cpu: 5)]
        let runs = HistoryGaps.runs(buckets) { $0[.cpu] != nil }
        #expect(runs.map { $0.map(\.start) } == [
            [0, 1, 2].map { Self.noon.addingTimeInterval($0 * 60) },
            [5, 6].map { Self.noon.addingTimeInterval($0 * 60) },
        ])
        let span = Self.noon.addingTimeInterval(-600) ... Self.noon.addingTimeInterval(600)
        let gaps = HistoryGaps.gaps(buckets, span: span, minimum: 60) { $0[.cpu] != nil }
        #expect(gaps == [
            Self.noon.addingTimeInterval(-600) ... Self.noon,
            Self.noon.addingTimeInterval(180) ... Self.noon.addingTimeInterval(300),
            Self.noon.addingTimeInterval(420) ... Self.noon.addingTimeInterval(600),
        ])
        // Nothing at all: the whole span is one gap, not a line at zero.
        #expect(HistoryGaps.gaps([HistoryBucket](), span: span, minimum: 60) { _ in true } == [span])
        #expect(HistoryGaps.runs([HistoryBucket]()) { _ in true }.isEmpty)
    }

    @Test func roundsAFewMinutesApartDrawOneLineButASleepOrARelaunchIsAGap() {
        // Low Power Mode with a 60 s closed interval: rounds 70 s apart
        // leave minutes without a bucket while FleetBar watched the host.
        var history = HostHistory()
        var date = Self.noon
        func round() {
            history.record(RoundReport(result: .reading(Self.reading(cpu: 10, at: date)), started: date, duration: 0))
        }
        for _ in 0 ..< 20 {
            round()
            date = date.addingTimeInterval(70)
        }
        let beforeSleep = date.addingTimeInterval(-70)
        // Asleep for two hours: the next round is too far from the last.
        date = date.addingTimeInterval(7_200)
        let afterSleep = date
        for _ in 0 ..< 5 {
            round()
            date = date.addingTimeInterval(70)
        }
        let now = date
        let span = Self.noon ... now
        let buckets = history.buckets(.minute, seconds: now.timeIntervalSince(Self.noon), now: now)
        // 25 rounds in 25 buckets, and minutes without one between them.
        #expect(buckets.count == 25)
        #expect(buckets[19].start.timeIntervalSince(buckets[0].start) / 60 > 19)
        let runs = HistoryGaps.runs(buckets) { $0[.cpu] != nil }
        #expect(runs.count == 2)
        let gaps = HistoryGaps.gaps(buckets, span: span, minimum: 60) { $0[.cpu] != nil }
        #expect(gaps == [HistoryTier.minute.start(of: beforeSleep).addingTimeInterval(60) ... HistoryTier.minute.start(of: afterSleep)])
        // The chart's marks merge across the watched minutes as well.
        let marks = ChartBuckets.merge(buckets, span: Self.noon.addingTimeInterval(-86_400 + now.timeIntervalSince(Self.noon)) ... now)
        #expect(HistoryGaps.runs(marks) { $0[.cpu] != nil }.count == 2)
        // A relaunch three minutes after the last round: the history read
        // back has no round before the new one, so the three minutes are
        // a gap.
        var relaunched = HostHistory()
        relaunched.load(history.track(.minute).buckets(in: Self.noon ... now))
        let lastRound = date.addingTimeInterval(-70)
        let back = date.addingTimeInterval(180)
        relaunched.record(RoundReport(result: .reading(Self.reading(cpu: 10, at: back)), started: back, duration: 0))
        let relaunchSpan = afterSleep ... back
        let after = relaunched.buckets(.minute, seconds: back.timeIntervalSince(afterSleep), now: back)
        let relaunchGaps = HistoryGaps.gaps(after, span: relaunchSpan, minimum: 60) { $0[.cpu] != nil }
        #expect(relaunchGaps == [HistoryTier.minute.start(of: lastRound).addingTimeInterval(60) ... HistoryTier.minute.start(of: back)])
    }

    // MARK: Chart marks

    @Test func chartsMergeBucketsIntoClockAlignedGroupsThatAFewHundredMarksHold() {
        #expect(ChartBuckets.groupSize(.minute, span: 86_400, limit: ChartBuckets.limit) == 5)
        #expect(ChartBuckets.groupSize(.tenMinutes, span: 7 * 86_400, limit: ChartBuckets.limit) == 3)
        // A recorder's ten minutes within a day are drawn as they are.
        #expect(ChartBuckets.groupSize(.tenMinutes, span: 86_400, limit: ChartBuckets.limit) == 1)
        #expect(ChartBuckets.groupSize(.minute, span: 3_600, limit: ChartBuckets.limit) == 1)
    }

    @Test func aGroupKeepsItsBucketsLeastAndMostAndNeverSpansAGapOrAChangeOfSource() {
        func minute(_ minute: Double, cpu: [Double]) -> HistoryBucket {
            var bucket = HistoryBucket(start: Self.noon.addingTimeInterval(minute * 60), tier: .minute)
            for value in cpu {
                bucket.add(answered: true, values: [(.cpu, value)])
            }
            return bucket
        }
        // 12:00-12:06 read, 12:07 missing, 12:08-12:09 read, then a
        // recorder's 12:10-12:20.
        var recorded = HistoryBucket(start: Self.noon.addingTimeInterval(600), tier: .tenMinutes, source: .recorder)
        recorded.add(answered: true, values: [(.cpu, 40)])
        let buckets = [
            minute(0, cpu: [10, 20]), minute(1, cpu: [30]), minute(2, cpu: [5]), minute(3, cpu: [50]), minute(4, cpu: [10]),
            minute(5, cpu: [20]), minute(6, cpu: [22]),
            minute(8, cpu: [24]), minute(9, cpu: [26]),
            recorded,
        ]
        let span = Self.noon.addingTimeInterval(-86_400 + 1_200) ... Self.noon.addingTimeInterval(1_200)
        let marks = ChartBuckets.merge(buckets, span: span)
        #expect(marks.map { $0.start.timeIntervalSince(Self.noon) } == [0, 300, 480, 600])
        #expect(marks.map { $0.end.timeIntervalSince(Self.noon) } == [300, 420, 600, 1_200])
        // 12:00-12:05: six rounds, mean of all, least and most of all.
        let first = marks[0][.cpu]
        #expect(first?.count == 6)
        #expect(first?.mean == Float(10 + 20 + 30 + 5 + 50 + 10) / 6)
        #expect(first?.min == 5)
        #expect(first?.max == 50)
        #expect(marks[0].contents.rounds == 6)
        #expect(marks.map(\.source) == [.rounds, .rounds, .rounds, .recorder])
        // The minute left out stays a gap between two marks.
        let gaps = HistoryGaps.gaps(marks, span: Self.noon ... Self.noon.addingTimeInterval(1_200), minimum: 60) { $0[.cpu] != nil }
        #expect(gaps == [Self.noon.addingTimeInterval(420) ... Self.noon.addingTimeInterval(480)])
    }

    // MARK: Files

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "fleetbar-history-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func aBucketReadsBackAsItWasWritten() throws {
        var bucket = HistoryBucket(start: Self.noon, tier: .minute)
        bucket.add(answered: true, values: [(.cpu, 12.345678), (.memoryUsed, 20_123_456_789), (.receive, 1_234), (.load1, 0.05)], sensors: ["k10temp/Tctl": 48.5])
        bucket.add(answered: true, values: [(.cpu, 30), (.memoryUsed, 20_000_000_000), (.receive, 0), (.load1, 0.25)])
        bucket.add(answered: false, values: [])
        let line = bucket.line
        #expect(!line.contains("\n"))
        let read = try #require(HistoryBucket(line: line, tier: .minute))
        #expect(read.start == bucket.start && read.rounds == 3 && read.answered == 2 && read.source == .rounds)
        for series in HistorySeries.allCases {
            guard let stat = bucket[series] else {
                #expect(read[series] == nil)
                continue
            }
            let back = try #require(read[series])
            #expect(back.count == stat.count)
            for (a, b) in [(back.mean, stat.mean), (back.min, stat.min), (back.max, stat.max)] {
                #expect(abs(a - b) <= max(abs(b), 1) * 1e-4, "\(series): \(a) vs \(b)")
            }
        }
        #expect(read.sensors["k10temp/Tctl"]?.mean == 48.5)
        // A line cut short, of another tier's boundary, or not a line at all.
        #expect(HistoryBucket(line: line.prefix(line.count - 3), tier: .minute) == nil)
        #expect(HistoryBucket(line: "1796126430\tf\t1\t1\tcpu=1,1,1,1", tier: .minute) == nil)
        #expect(HistoryBucket(line: "1796126460\tf\t1\t1\tcpu=1,1,1,1", tier: .tenMinutes) == nil)
        #expect(HistoryBucket(line: "garbage", tier: .minute) == nil)
        // A code from a newer build is skipped, the rest read.
        #expect(HistoryBucket(line: "1796126400\tf\t1\t1\tnew=1,1,1,1\tcpu=5,5,5,1", tier: .minute)?[.cpu]?.mean == 5)
    }

    @Test func theStoreKeepsADayOfMinutesAndAWeekOfTenMinutesOnDisk() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(directory: root)
        // Nine days of a host's rounds every 30 s, as the app writes them.
        var history = HostHistory()
        let start = Self.noon.addingTimeInterval(-9 * 86_400)
        for step in 0 ..< (9 * 2_880) {
            let date = start.addingTimeInterval(Double(step) * 30)
            let closed = history.record(RoundReport(result: .reading(Self.reading(cpu: Double(step % 100), at: date)), started: date, duration: 0.05))
            store.append(closed, key: "ssh:build-vm")
        }
        store.flush()
        let files = HistoryFiles(directory: root.appending(path: HistoryStore.folder(for: "ssh:build-vm")).path(percentEncoded: false))
        // Old days' files went as the tiers stopped keeping them.
        #expect(files.files(of: .minute).count == 2)
        #expect(files.files(of: .tenMinutes).count == 8)
        let loaded = store.load(key: "ssh:build-vm", now: Self.noon)
        let minutes = loaded.filter { $0.tier == .minute }
        let tens = loaded.filter { $0.tier == .tenMinutes }
        #expect(minutes.count == 1_439)
        #expect(tens.count == 7 * 144 - 1)
        // Read back into a fresh history, the buckets are the ones written.
        var relaunched = HostHistory()
        relaunched.load(loaded)
        let span = HistoryRange.day.seconds
        #expect(relaunched.buckets(.minute, seconds: span, now: Self.noon) == history.buckets(.minute, seconds: span, now: Self.noon).dropLast().map { $0 })
        // One line per bucket closed: nine days of minutes and of ten minutes,
        // less the two still open.
        let statistics = store.statistics
        #expect(statistics.lines == 9 * 1_440 - 1 + 9 * 144 - 1)
        #expect(statistics.bytes > 0 && statistics.writes > 0)
    }

    @Test func linesOfTheSameBucketAddUpAndATornLineIsSkipped() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = HistoryFiles(directory: root.path(percentEncoded: false))
        var before = HistoryBucket(start: Self.noon, tier: .minute)
        before.add(answered: true, values: [(.cpu, 10)])
        var after = HistoryBucket(start: Self.noon, tier: .minute)
        after.add(answered: true, values: [(.cpu, 30)])
        try files.append([before]) { $0.retention }
        // The app quit within the minute and came back: a second line.
        try files.append([after]) { $0.retention }
        // A crash in the middle of a line.
        let path = root.appending(path: HistoryFiles.fileName(tier: .minute, day: HistoryFiles.day(of: Self.noon))).path(percentEncoded: false)
        let handle = try #require(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("1796126460\tf\t2\t2\tcpu=4".utf8))
        try handle.close()
        let read = files.read(.minute, since: Self.noon.addingTimeInterval(-60))
        #expect(read.count == 1)
        #expect(read.first?.rounds == 2 && read.first?[.cpu]?.mean == 20)
        // Files are the user's alone.
        var status = stat()
        #expect(stat(path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        #expect(stat(root.path(percentEncoded: false), &status) == 0 && status.st_mode & 0o777 == 0o700)
    }

    @Test func aRemovedHostsHistoryGoesAndTheOthersStay() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(directory: root)
        var bucket = HistoryBucket(start: Self.noon, tier: .minute)
        bucket.add(answered: true, values: [(.cpu, 1)])
        for key in ["local", "ssh:build-vm", "ssh:old-vm", "ssh:user@studio-mac:2222"] {
            store.append([bucket], key: key)
        }
        store.remove(key: "ssh:old-vm")
        store.flush()
        #expect(store.load(key: "ssh:old-vm", now: Self.noon).isEmpty)
        #expect(store.load(key: "ssh:build-vm", now: Self.noon).count == 1)
        store.prune(keeping: ["local", "ssh:user@studio-mac:2222"])
        store.flush()
        let folders = try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
        #expect(folders == ["local", HistoryStore.folder(for: "ssh:user@studio-mac:2222")])
        // Any destination makes a safe folder name, never the same for two.
        #expect(HistoryStore.folder(for: "ssh:../../etc").allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) })
        #expect(HistoryStore.folder(for: "ssh:a/b") != HistoryStore.folder(for: "ssh:a_b"))
        // A run beside the app reads but never writes or removes.
        let readOnly = HistoryStore(directory: root, mode: .readOnly)
        readOnly.append([bucket], key: "ssh:other")
        readOnly.prune(keeping: [])
        readOnly.flush()
        #expect(readOnly.load(key: "local", now: Self.noon).count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: HistoryStore.folder(for: "ssh:other")).path(percentEncoded: false)))
    }

    // MARK: Backfill

    static func recorder(_ minutes: Double, cpu: Double) -> HistoryBucket {
        var bucket = HistoryBucket(start: noon.addingTimeInterval(minutes * 60), tier: .tenMinutes, source: .recorder)
        bucket.add(answered: true, values: [(.cpu, cpu), (.roundSpacing, 600)])
        return bucket
    }

    /// FleetBar's rounds every 30 s over `seconds` (from noon), as a
    /// running app reads a host; the first follows a launch or a pause.
    static func rounds(_ history: inout HostHistory, from: Double, to: Double, cpu: Double = 50) {
        for second in stride(from: from, through: to, by: 30) {
            let date = noon.addingTimeInterval(second)
            history.record(RoundReport(result: .reading(reading(cpu: cpu, at: date)), started: date, duration: 0.01), continuous: second != from)
        }
    }

    @Test func aRecordersBucketsAreKeptBesideFleetBarsAndFetchedOnce() {
        var history = HostHistory()
        Self.rounds(&history, from: 0, to: 20 * 60)
        #expect(history.recordedSince(now: Self.noon.addingTimeInterval(3_600)) == Self.noon.addingTimeInterval(3_600 - 7 * 86_400))
        // The recorder's 12:10 overlaps FleetBar's; both are kept.
        let offered = [Self.recorder(10, cpu: 99), Self.recorder(30, cpu: 7), Self.recorder(40, cpu: 8), Self.recorder(50, cpu: 9)]
        let taken = history.backfill(offered, now: Self.noon.addingTimeInterval(3_600))
        #expect(taken.count == 4)
        #expect(history.recorded.closed.map { $0[.cpu]?.mean } == [99, 7, 8, 9])
        #expect(history.buckets(.tenMinutes, seconds: 3_600, now: Self.noon.addingTimeInterval(3_600)).allSatisfy { $0.source == .rounds })
        // Asked again from after the newest: nothing is fetched twice.
        #expect(history.recordedSince(now: Self.noon.addingTimeInterval(3_600)) == Self.noon.addingTimeInterval(3_600))
        #expect(history.backfill(offered, now: Self.noon.addingTimeInterval(3_600)).isEmpty)
        // FleetBar's own buckets never go in as a recorder's.
        var own = HistoryBucket(start: Self.noon.addingTimeInterval(3_600), tier: .tenMinutes)
        own.add(answered: true, values: [(.cpu, 1)])
        #expect(history.backfill([own], now: Self.noon.addingTimeInterval(7_200)).isEmpty)
        // Written with their source, they read back into the recorder's place.
        var relaunched = HostHistory()
        relaunched.load(taken.compactMap { HistoryBucket(line: $0.line, tier: .tenMinutes) })
        #expect(relaunched.recorded.closed.count == 4)
        #expect(relaunched.track(.tenMinutes).closed.isEmpty)
    }

    @Test func aGapShorterThanTwentyMinutesIsFilledInBothViewsEdgesIncluded() throws {
        // FleetBar read 12:00-12:21, quit at 12:21:28, and was running again
        // at 12:35:52 (the gap of the end-to-end check, shifted to noon);
        // the recorder kept every ten minutes.
        var history = HostHistory()
        Self.rounds(&history, from: 0, to: 21 * 60)
        Self.rounds(&history, from: 35 * 60 + 52, to: 45 * 60)
        let now = Self.noon.addingTimeInterval(45 * 60 + 30)
        _ = history.backfill([0, 10, 20, 30].map { Self.recorder($0, cpu: 5) }, now: now)

        // 24 hours: the recorder fills exactly the minutes without rounds,
        // the gap's partial ten minutes at both ends included.
        let day = history.longRange(.day, now: now)
        let marks = ChartBuckets.chart(own: day.own, recorded: day.recorded, span: now.addingTimeInterval(-86_400) ... now)
        let filled = marks.filter { $0.source == .recorder }
        #expect(filled.map { $0.start.timeIntervalSince(Self.noon) / 60 } == [22, 30])
        #expect(filled.map { $0.end.timeIntervalSince(Self.noon) / 60 } == [30, 35])
        let watched = Self.noon ... now
        #expect(HistoryGaps.gaps(marks, span: watched, minimum: 60) { $0[.cpu] != nil }.isEmpty)
        #expect(HistoryGaps.runs(marks.filter { $0.end > Self.noon }) { $0[.cpu] != nil }.count == 1)

        // 7 days: the partial ten minutes at the gap's edges give way to the
        // recorder's whole ones; FleetBar's whole ones stay.
        let week = history.longRange(.week, now: now)
        let tens = ChartBuckets.chart(own: week.own, recorded: week.recorded, span: now.addingTimeInterval(-7 * 86_400) ... now, limit: 10_000)
        let sources = tens.filter { $0.end > Self.noon }.map { ($0.start.timeIntervalSince(Self.noon) / 60, $0.source) }
        #expect(sources.map(\.0) == [0, 10, 20, 30, 40])
        #expect(sources.map(\.1) == [.rounds, .rounds, .recorder, .recorder, .rounds])
    }

    @Test func aGapTheRecorderDidNotSeeStaysAGap() throws {
        var history = HostHistory()
        Self.rounds(&history, from: 0, to: 21 * 60)
        Self.rounds(&history, from: 35 * 60 + 52, to: 45 * 60)
        let now = Self.noon.addingTimeInterval(45 * 60 + 30)
        // The server was down too: the recorder has 12:00 and 12:10 only.
        _ = history.backfill([0, 10].map { Self.recorder($0, cpu: 5) }, now: now)
        let day = history.longRange(.day, now: now)
        let marks = ChartBuckets.chart(own: day.own, recorded: day.recorded, span: now.addingTimeInterval(-86_400) ... now)
        #expect(marks.allSatisfy { $0.source == .rounds })
        #expect(HistoryGaps.gaps(marks, span: Self.noon ... now, minimum: 60) { $0[.cpu] != nil } == [Self.noon.addingTimeInterval(22 * 60) ... Self.noon.addingTimeInterval(35 * 60)])
        // Over a week FleetBar's partial ten minutes are all there is.
        let week = history.longRange(.week, now: now)
        let tens = ChartBuckets.chart(own: week.own, recorded: week.recorded, span: now.addingTimeInterval(-7 * 86_400) ... now, limit: 10_000)
        #expect(tens.filter { $0.end > Self.noon }.allSatisfy { $0.source == .rounds })
    }

    @Test func aLongGapIsFilledWithWholeTenMinutesAndItsEdgesCut() throws {
        // Asleep 12:21:28-15:05:52.
        var history = HostHistory()
        Self.rounds(&history, from: 0, to: 21 * 60)
        Self.rounds(&history, from: 3 * 3_600 + 5 * 60 + 52, to: 3 * 3_600 + 20 * 60)
        let now = Self.noon.addingTimeInterval(3 * 3_600 + 20 * 60 + 30)
        _ = history.backfill(stride(from: 0.0, through: 180, by: 10).map { Self.recorder($0, cpu: 5) }, now: now)
        let day = history.longRange(.day, now: now)
        let marks = ChartBuckets.chart(own: day.own, recorded: day.recorded, span: now.addingTimeInterval(-86_400) ... now)
        #expect(HistoryGaps.gaps(marks, span: Self.noon ... now, minimum: 60) { $0[.cpu] != nil }.isEmpty)
        let filled = marks.filter { $0.source == .recorder }
        // From the minute after the last round to the launch's minute, the
        // recorder's own ten minutes between.
        #expect(filled.first?.start == Self.noon.addingTimeInterval(22 * 60))
        #expect(filled.last?.end == Self.noon.addingTimeInterval(3 * 3_600 + 5 * 60))
        #expect(filled.dropFirst().dropLast().allSatisfy { $0.end.timeIntervalSince($0.start) == 600 })
    }

    @Test func aRoundOlderThanTheOpenBucketGoesIntoItsOwnBucket() {
        var track = BucketTrack(tier: .minute)
        _ = track.add(date: Self.noon, answered: true, values: [(.cpu, 10)])
        _ = track.add(date: Self.noon.addingTimeInterval(120), answered: true, values: [(.cpu, 10)])
        // The clock went back a minute and a half.
        let kept = track.add(date: Self.noon.addingTimeInterval(30), answered: true, values: [(.cpu, 30)])
        #expect(kept.map(\.start) == [Self.noon])
        #expect(track.closed.first?[.cpu]?.mean == 20)
        #expect(track.open?.start == Self.noon.addingTimeInterval(120))
    }

    @Test func aBucketReadBackForTheOpenStretchIsNotWrittenTwice() {
        var track = BucketTrack(tier: .minute)
        _ = track.add(date: Self.noon.addingTimeInterval(10), answered: true, values: [(.cpu, 30)])
        // The app quit at 12:00:05 and wrote that minute's rounds so far.
        var before = HistoryBucket(start: Self.noon, tier: .minute)
        before.add(answered: true, values: [(.cpu, 10)])
        track.merge(before, policy: .combine)
        // Shown together…
        #expect(track.buckets(in: Self.noon ... Self.noon.addingTimeInterval(60)).first?[.cpu]?.mean == 20)
        // …but only the rounds since the relaunch are written at the close.
        let kept = track.add(date: Self.noon.addingTimeInterval(60), answered: true, values: [(.cpu, 1)])
        #expect(kept.first?.rounds == 1 && kept.first?[.cpu]?.mean == 30)
        #expect(track.closed.first?.rounds == 2)
    }

    // MARK: The time axis

    @Test func theAxisLabelsHoursForADayAndDaysForAWeek() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let now = Self.noon // 21:00 in Tokyo
        let day = now.addingTimeInterval(-86_400) ... now
        // 11/30 21:00 to 12/1 21:00 in Tokyo: every three hours, the day at
        // midnight; none at the edges, where a label would be cut.
        let dayTicks = HistoryAxis.ticks(day, calendar: calendar)
        #expect(dayTicks.map { HistoryAxis.label($0, span: day, calendar: calendar) } == ["12/1", "03:00", "06:00", "09:00", "12:00", "15:00", "18:00"])
        // A week: the midnights, the first too close to the left edge.
        let week = now.addingTimeInterval(-7 * 86_400) ... now
        let weekTicks = HistoryAxis.ticks(week, calendar: calendar)
        #expect(weekTicks.map { HistoryAxis.label($0, span: week, calendar: calendar) } == ["11/26", "11/27", "11/28", "11/29", "11/30", "12/1"])
        #expect(weekTicks.allSatisfy { calendar.component(.hour, from: $0) == 0 && calendar.component(.minute, from: $0) == 0 })
        // Short spans keep their round minutes.
        let hour = now.addingTimeInterval(-3_600) ... now
        #expect(HistoryAxis.ticks(hour, calendar: calendar).allSatisfy { Int($0.timeIntervalSince1970) % 600 == 0 })
        #expect(HistoryAxis.label(now, span: hour, calendar: calendar) == "21:00")
        // A bucket's stretch.
        #expect(HistoryAxis.stretch(now, now.addingTimeInterval(60), span: day, calendar: calendar) == "21:00–21:01")
        #expect(HistoryAxis.stretch(now, now.addingTimeInterval(600), span: week, calendar: calendar) == "12/1 21:00–21:10")
    }
}
