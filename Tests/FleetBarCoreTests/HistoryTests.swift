import FleetBarCore
import Foundation
import Testing

@Suite struct HistoryTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func reading(at date: Date, cpu: Double, receive: Int = 0, table: ProcessTable? = nil) -> HostReading {
        HostReading(
            hostname: "h", release: "r", kernel: "Linux", uptimeSeconds: 1, cpuPercent: cpu, cores: 2,
            load1: 1, load5: 1, load15: 1, memoryUsedBytes: 1, memoryTotalBytes: 2, swapUsedBytes: 0, swapTotalBytes: 0,
            disks: [], receiveBytesPerSecond: receive, transmitBytesPerSecond: 0, topProcesses: [], date: date,
            interfaces: [InterfaceTraffic(device: "eth0", receive: receive, transmit: 10, isPhysical: true)],
            processTable: table
        )
    }

    @Test func aRingBufferKeepsTheNewest() {
        var buffer = RingBuffer<Int>(capacity: 3)
        #expect(buffer.isEmpty && buffer.last == nil)
        for value in 1 ... 5 { buffer.append(value) }
        #expect(buffer.elements == [3, 4, 5])
        #expect(buffer.count == 3)
        #expect(buffer.last == 5)
        #expect(buffer.suffix(2) == [4, 5])
    }

    @Test func theHistoryHoldsAnHourAtTheOpenInterval() {
        var history = HostHistory()
        for round in 0 ..< 1_300 {
            let date = start.addingTimeInterval(Double(round) * 3)
            history.record(RoundReport(result: .reading(reading(at: date, cpu: Double(round % 100))), started: date, duration: 0.2))
        }
        #expect(history.samples.count == HostHistory.capacity)
        let now = start.addingTimeInterval(1_299 * 3)
        #expect(history.samples(in: .fiveMinutes, now: now).count == 101)
        #expect(history.samples(in: .fifteenMinutes, now: now).count == 301)
        #expect(history.samples(in: .hour, now: now).count == 1_200)
    }

    @Test func failedRoundsAreKeptWithTheirRoundTrip() {
        var history = HostHistory()
        history.record(RoundReport(result: .empty, started: start, duration: 10))
        history.record(RoundReport(result: .baseline, started: start.addingTimeInterval(12), duration: 0.4))
        let samples = history.samples.elements
        #expect(samples.map(\.answered) == [false, true])
        #expect(samples.map(\.roundTrip) == [10, 0.4])
        #expect(samples[0].date == start.addingTimeInterval(10))
        #expect(samples[0].cpu == nil)
    }

    @Test func interfaceTotalsAddRateTimesTime() {
        var history = HostHistory()
        history.record(RoundReport(result: .reading(reading(at: start, cpu: 1, receive: 1_000)), started: start, duration: 0))
        history.record(RoundReport(result: .reading(reading(at: start.addingTimeInterval(3), cpu: 1, receive: 2_000)), started: start, duration: 0))
        #expect(history.interfaceTotals["eth0"] == InterfaceTotal(received: 6_000, sent: 30))
    }

    @Test func aProcessListShownForSeveralRoundsIsOneSample() {
        var history = HostHistory()
        let process = ProcessUsage(pid: 9, command: "app", user: "u", cpuPercent: 1, residentBytes: 100)
        let table = ProcessTable(byCPU: [process], byMemory: [process], date: start, allUsers: true)
        for round in 0 ..< 3 {
            let date = start.addingTimeInterval(Double(round) * 3)
            history.record(RoundReport(result: .reading(reading(at: date, cpu: 1, table: table)), started: date, duration: 0))
        }
        #expect(history.processMemory.count == 1)
        #expect(history.processMemory.last?.residentBytes[ProcessKey(pid: 9, command: "app")] == 100)
    }

    @Test func downsamplingKeepsDropsAndSlowRounds() {
        var samples: [HistorySample] = []
        for index in 0 ..< 1_200 {
            var sample = HistorySample(date: start.addingTimeInterval(Double(index) * 3), answered: index != 601, roundTrip: index == 900 ? 5 : 0.2)
            sample.cpu = 50
            samples.append(sample)
        }
        let reduced = HistorySample.downsample(samples, maxPoints: 300)
        #expect(reduced.count == 300)
        #expect(reduced.filter { !$0.answered }.count == 1)
        #expect(reduced.map(\.roundTrip).max() == 5)
        #expect(reduced.allSatisfy { $0.cpu == 50 })
        #expect(reduced.last?.date == samples.last?.date)
        #expect(HistorySample.downsample(Array(samples.prefix(100)), maxPoints: 300).count == 100)
    }
}

@Suite struct LeakDetectorTests {
    private let mib = 1_048_576.0
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// One sample every 30 s with the given resident sizes per process.
    private func samples(_ series: [ProcessKey: [Double?]]) -> [ProcessMemorySample] {
        let length = series.values.map(\.count).max() ?? 0
        return (0 ..< length).map { index in
            var resident: [ProcessKey: Double] = [:]
            for (key, values) in series where index < values.count {
                if let value = values[index] { resident[key] = value }
            }
            return ProcessMemorySample(date: start.addingTimeInterval(Double(index) * 30), residentBytes: resident)
        }
    }

    private let app = ProcessKey(pid: 100, command: "app")

    @Test func aSteadyClimbWithNoiseIsASuspect() throws {
        let noise: [Double] = [0.4, -0.3, 0.2, -0.4, 0.1, 0.3, -0.2, 0.0, -0.1, 0.4, -0.3, 0.2, 0.1, -0.2, 0.3, -0.4, 0.2, 0.0, -0.1, 0.3]
        let climb = (0 ..< 20).map { (200 + Double($0) * 2 + noise[$0]) * mib }
        let finding = try #require(LeakDetector.analyze(samples([app: climb]), range: 900)[app])
        #expect(finding.rising)
        #expect(finding.change > 30 * mib)
    }

    @Test func flatNoiseIsNot() throws {
        let flat = (0 ..< 20).map { (300 + ($0.isMultiple(of: 2) ? 3 : -3)) * mib }
        #expect(try #require(LeakDetector.analyze(samples([app: flat]), range: 900)[app]).rising == false)
    }

    @Test func aShortSpikeIsNot() throws {
        var values = (0 ..< 20).map { _ in 300 * mib }
        values[9] = 900 * mib
        values[10] = 850 * mib
        #expect(try #require(LeakDetector.analyze(samples([app: values]), range: 900)[app]).rising == false)
        // A spike in the very last sample is not a trend either.
        var late = (0 ..< 20).map { _ in 300 * mib }
        late[19] = 900 * mib
        #expect(try #require(LeakDetector.analyze(samples([app: late]), range: 900)[app]).rising == false)
    }

    @Test func aRestartedProcessIsNotFollowedAcrossPids() throws {
        // It climbed, restarted as pid 101 and now sits low and flat.
        let restarted = ProcessKey(pid: 101, command: "app")
        let before: [Double?] = (0 ..< 12).map { (200 + Double($0) * 10) * mib } + Array(repeating: nil, count: 8)
        let after: [Double?] = Array(repeating: nil, count: 12) + (0 ..< 8).map { _ in 150 * mib }
        let findings = LeakDetector.analyze(samples([app: before, restarted: after]), range: 900)
        #expect(try #require(findings[app]).rising == false)
        #expect(try #require(findings[restarted]).rising == false)
    }

    @Test func tooFewSamplesOrTooShortASpanSayNothing() throws {
        let climb = (0 ..< 5).map { (200 + Double($0) * 20) * mib }
        #expect(try #require(LeakDetector.analyze(samples([app: climb]), range: 300)[app]).rising == false)
        // Six samples 30 s apart span 150 s, under 30% of an hour.
        let six = (0 ..< 6).map { (200 + Double($0) * 20) * mib }
        #expect(try #require(LeakDetector.analyze(samples([app: six]), range: 3_600)[app]).rising == false)
        #expect(try #require(LeakDetector.analyze(samples([app: six]), range: 300)[app]).rising)
    }

    @Test func aSmallRiseIsNoise() throws {
        let creep = (0 ..< 20).map { (300 + Double($0) * 0.1) * mib }
        #expect(try #require(LeakDetector.analyze(samples([app: creep]), range: 900)[app]).rising == false)
    }
}

@Suite struct ChartScaleTests {
    @Test(arguments: [
        (0.0, 1_000.0, "KB/s", 250.0),
        (999, 1_000, "KB/s", 250),
        (1_200, 2_000, "KB/s", 500),
        (4_900_000, 5_000_000, "MB/s", 1_000_000),
        (12_000_000, 20_000_000, "MB/s", 5_000_000),
        (120_000_000, 200_000_000, "MB/s", 50_000_000),
        (600_000_000, 1_000_000_000, "GB/s", 250_000_000),
        (2_400_000_000, 5_000_000_000, "GB/s", 1_000_000_000),
    ])
    func networkRatesGetARoundAxis(maximum: Double, upper: Double, unit: String, step: Double) {
        let scale = ChartScale.rate(maximum: maximum)
        #expect(scale.upperBound == upper)
        #expect(scale.unit == unit)
        #expect(scale.step == step)
        #expect(scale.upperBound >= maximum)
    }

    @Test func ticksAndLabelsReadWell() {
        let scale = ChartScale.rate(maximum: 1_500_000)
        #expect(scale.ticks == [0, 500_000, 1_000_000, 1_500_000, 2_000_000])
        #expect(scale.ticks.map(scale.label) == ["0 MB/s", "0.5 MB/s", "1 MB/s", "1.5 MB/s", "2 MB/s"])
        #expect(scale.upperLabel == "2 MB/s")
        #expect(ChartScale.rate(maximum: .nan).upperBound == 1_000)
    }

    @Test(arguments: [(0.0, 1.0, 0.25), (3.7, 5, 1), (18, 20, 5), (37, 50, 10), (100, 100, 25), (120, 200, 50)])
    func plainAxesUseTheOneTwoFiveSeries(maximum: Double, upper: Double, step: Double) {
        let scale = ChartScale.linear(maximum: maximum, unit: "ms")
        #expect(scale.upperBound == upper)
        #expect(scale.step == step)
        #expect(ChartScale.linear(maximum: 3).label(2.5) == "2.5")
    }

    @Test func memoryUsesPowersOf1024() {
        let scale = ChartScale.bytes(maximum: 48 * 1_073_741_824)
        #expect(scale.unit == "GiB")
        #expect(scale.upperBound == 50 * 1_073_741_824)
    }
}
