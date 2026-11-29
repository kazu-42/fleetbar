import Darwin
import FleetBarCore
import Foundation
import MachineStatus
import os
import Testing

/// Collects strings from any task.
private final class Recorder: Sendable {
    private let items = OSAllocatedUnfairLock<[String]>(initialState: [])

    func record(_ item: String) {
        items.withLock { $0.append(item) }
    }

    var all: [String] {
        items.withLock { $0 }
    }
}

/// CPU time in Mach units, as proc_pidinfo reports it.
private func machUnits(seconds: Double) -> UInt64 {
    UInt64((seconds * 1_000_000_000 / MachTime.nanosecondsPerUnit).rounded())
}

/// A Mac whose every counter follows its clock: the CPUs are 25% busy,
/// en0 receives 1 000 B/s and sends 500 B/s, en1 receives 100 B/s, the
/// tunnel utun0 (not counted) 9 999 B/s, and three processes use 150%, 50%
/// and 25% of a core.
private final class FakeMac: LocalSource {
    var clock = 1_000.0
    var processReads = 0
    var sleeps: [Double] = []
    /// Added to en0's received counter, to move it near a wrap.
    var en0Offset: UInt64 = 0
    var en0LastChange: Int64 = 1

    func advance(_ seconds: Double) {
        clock += seconds
    }

    func cpuTicks() -> CPUTicks? {
        let ticks = clock * 100 * 4
        return CPUTicks(user: UInt32(ticks * 0.2), system: UInt32(ticks * 0.05), idle: UInt32(ticks * 0.75), nice: 0)
    }

    func memory() -> MemoryReading? {
        MemoryReading(totalBytes: 16 << 30, usedBytes: 6 << 30, swapTotalBytes: 2 << 30, swapUsedBytes: 1 << 30)
    }

    func interfaceCounters() -> [String: InterfaceCounters] {
        func counter(_ bytesPerSecond: Double, offset: UInt64 = 0) -> UInt32 {
            UInt32(truncatingIfNeeded: UInt64(clock * bytesPerSecond) + offset)
        }
        return [
            "en0": InterfaceCounters(received: counter(1_000, offset: en0Offset), sent: counter(500), lastChange: en0LastChange),
            "en1": InterfaceCounters(received: counter(100), sent: 0, lastChange: 1),
            "utun0": InterfaceCounters(received: counter(9_999), sent: counter(9_999), lastChange: 1),
        ]
    }

    func disks() -> [DiskUsage] {
        let gib = 1_073_741_824.0
        return [
            DiskUsage(mountPoint: "/", sizeBytes: 500 * gib, usedBytes: 20 * gib, freeBytes: 300 * gib),
            DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 500 * gib, usedBytes: 180 * gib, freeBytes: 300 * gib),
        ]
    }

    func system() -> SystemReading {
        SystemReading(hostname: "Fake-Mac.local", release: "macOS 27.0", cores: 4, uptimeSeconds: clock, load1: 1.234, load5: 0.5, load15: 0.25)
    }

    /// Process 40 is idle but the largest in memory.
    func processTimes() -> ProcessTimes {
        processReads += 1
        return [
            10: ProcessSample(cpuTime: machUnits(seconds: clock * 0.5), residentBytes: 100 << 20),
            20: ProcessSample(cpuTime: machUnits(seconds: clock * 0.25), residentBytes: 300 << 20),
            30: ProcessSample(cpuTime: machUnits(seconds: clock * 1.5), residentBytes: 200 << 20),
            40: ProcessSample(cpuTime: 0, residentBytes: 900 << 20),
        ]
    }

    func processDetails(pid: Int32) -> ProcessDetails? {
        ProcessDetails(command: "process\(pid)", user: "me")
    }

    func now() -> Double {
        clock
    }

    func sleep(seconds: Double) async {
        sleeps.append(seconds)
        clock += seconds
    }
}

@Suite struct LocalHostSamplerTests {
    private let closed = RoundRequest(processes: false)
    private let open = RoundRequest(processes: true)

    private func reading(_ result: RoundResult) throws -> HostReading {
        guard case let .reading(reading) = result else {
            throw ReadingMissing(result: result)
        }
        return reading
    }

    private struct ReadingMissing: Error {
        var result: RoundResult
    }

    @Test func aRoundReadsEveryFigureFromTheSource() async throws {
        let mac = FakeMac()
        let sampler = LocalHostSampler(source: mac)
        #expect(await sampler.sample(closed) == .baseline)
        mac.advance(30)
        let reading = try reading(await sampler.sample(closed))
        #expect(abs(reading.cpuPercent - 25) < 0.01)
        #expect(reading.cores == 4)
        #expect(reading.kernel == "Darwin")
        #expect(reading.hostname == "Fake-Mac.local")
        #expect(reading.release == "macOS 27.0")
        #expect(reading.load1 == 1.23)
        #expect(reading.memoryTotalBytes == Double(16 << 30))
        #expect(reading.memoryUsedBytes == Double(6 << 30))
        #expect(reading.swapUsedBytes == Double(1 << 30))
        // The tunnel is left out: en0 and en1 only.
        #expect(reading.receiveBytesPerSecond == 1_100)
        #expect(reading.transmitBytesPerSecond == 500)
        // The sealed system volume gives way to the data volume.
        #expect(reading.disks.map(\.mountPoint) == ["/System/Volumes/Data"])
        #expect(reading.disks.first?.percent == 38)
        #expect(reading.topProcesses.isEmpty)
    }

    @Test func closedRoundsNeverReadProcesses() async throws {
        let mac = FakeMac()
        let sampler = LocalHostSampler(source: mac)
        #expect(await sampler.sample(closed) == .baseline)
        for _ in 0 ..< 3 {
            mac.advance(30)
            #expect(try reading(await sampler.sample(closed)).topProcesses.isEmpty)
        }
        #expect(mac.processReads == 0)
    }

    @Test func openRoundsListTheBusiestProcesses() async throws {
        let mac = FakeMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(closed)
        mac.advance(30)
        _ = await sampler.sample(closed)

        // The first open round has no recent process reading: it takes two,
        // half a second apart.
        mac.advance(3)
        let first = try reading(await sampler.sample(open))
        #expect(mac.sleeps == [LocalHostSampler.processWarmup])
        #expect(mac.processReads == 2)
        #expect(first.topProcesses.map(\.pid) == [30, 10, 20])
        #expect(first.topProcesses.map(\.command) == ["process30", "process10", "process20"])
        #expect(zip(first.topProcesses.map(\.cpuPercent), [150.0, 50, 25]).allSatisfy { abs($0 - $1) < 0.01 })

        // The next one differences against it, without waiting.
        mac.advance(3)
        let second = try reading(await sampler.sample(open))
        #expect(mac.sleeps.count == 1)
        #expect(mac.processReads == 3)
        #expect(second.topProcesses.map(\.pid) == [30, 10, 20])

        // Closing drops the reading; opening again warms up again.
        mac.advance(30)
        #expect(try reading(await sampler.sample(closed)).topProcesses.isEmpty)
        #expect(mac.processReads == 3)
        mac.advance(3)
        #expect(try reading(await sampler.sample(open)).topProcesses.count == 3)
        #expect(mac.sleeps.count == 2)
    }

    @Test func aStaleProcessReadingIsNotDifferenced() async throws {
        let mac = FakeMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(open)
        mac.advance(3)
        _ = try reading(await sampler.sample(open))
        #expect(mac.sleeps.isEmpty)
        mac.advance(LocalHostSampler.processBaselineLimit + 1)
        _ = try reading(await sampler.sample(open))
        #expect(mac.sleeps == [LocalHostSampler.processWarmup])
    }

    @Test func aBaselineRoundThatAsksForProcessesPreparesTheNext() async throws {
        // --json: a baseline, then a reading a second later, no warm-up.
        let mac = FakeMac()
        let sampler = LocalHostSampler(source: mac)
        #expect(await sampler.sample(open) == .baseline)
        mac.advance(1)
        let reading = try reading(await sampler.sample(open))
        #expect(mac.sleeps.isEmpty)
        #expect(reading.topProcesses.map(\.pid) == [30, 10, 20])
    }

    @Test func aWrappedInterfaceCounterStillGivesTheRate() async throws {
        let mac = FakeMac()
        // en0 wraps between the two rounds.
        mac.en0Offset = UInt64(UInt32.max) - UInt64(mac.clock * 1_000) - 1_500
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(closed)
        mac.advance(3)
        #expect(try reading(await sampler.sample(closed)).receiveBytesPerSecond == 1_100)
    }

    @Test func aRecreatedInterfaceIsLeftOutInsteadOfSpiking() async throws {
        let mac = FakeMac()
        mac.en0Offset = 3_000_000_000
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(closed)
        // Plugged in again: the counter starts over and the interface has
        // changed state.
        mac.en0Offset = 0
        mac.en0LastChange = 2
        mac.advance(3)
        #expect(try reading(await sampler.sample(closed)).receiveBytesPerSecond == 100)
        mac.advance(3)
        #expect(try reading(await sampler.sample(closed)).receiveBytesPerSecond == 1_100)
    }
}

@Suite struct LocalArithmeticTests {
    @Test func cpuTicksAreDifferencedAcrossAWrap() throws {
        let earlier = CPUTicks(user: .max - 49, system: 10, idle: .max - 99, nice: 0)
        let later = CPUTicks(user: 50, system: 10, idle: 200, nice: 0)
        // 100 busy ticks, 300 idle ones.
        #expect(try #require(later.busyPercent(since: earlier)) == 25)
    }

    @Test func noTickMeansNoPercent() {
        let ticks = CPUTicks(user: 5, system: 5, idle: 5, nice: 5)
        #expect(ticks.busyPercent(since: ticks) == nil)
    }

    @Test func niceTimeIsBusy() throws {
        let earlier = CPUTicks(user: 0, system: 0, idle: 0, nice: 0)
        #expect(try #require(CPUTicks(user: 0, system: 0, idle: 50, nice: 50).busyPercent(since: earlier)) == 50)
    }

    @Test func interfaceCountersAreDifferencedModulo32Bits() throws {
        let earlier = InterfaceCounters(received: .max - 9, sent: 100, lastChange: 7)
        let moved = try #require(InterfaceCounters(received: 5, sent: 150, lastChange: 7).bytes(since: earlier))
        #expect(moved.received == 15)
        #expect(moved.sent == 50)
    }

    @Test func aCounterThatStartedOverIsNotAWrap() {
        let earlier = InterfaceCounters(received: 3_000_000_000, sent: 100, lastChange: 7)
        #expect(InterfaceCounters(received: 2_000, sent: 10, lastChange: 8).bytes(since: earlier) == nil)
    }

    @Test func aStateChangeAloneKeepsTheCount() throws {
        // Wi-Fi reassociating changes the state but not the counters.
        let earlier = InterfaceCounters(received: 1_000, sent: 100, lastChange: 7)
        let moved = try #require(InterfaceCounters(received: 3_000, sent: 300, lastChange: 8).bytes(since: earlier))
        #expect(moved.received == 2_000)
        #expect(moved.sent == 200)
    }

    @Test func ratesCoverInterfacesInBothReadings() {
        let before = [
            "en0": InterfaceCounters(received: 0, sent: 0, lastChange: 1),
            "en5": InterfaceCounters(received: 0, sent: 0, lastChange: 1),
        ]
        let after = [
            "en0": InterfaceCounters(received: 3_000, sent: 1_500, lastChange: 1),
            "en7": InterfaceCounters(received: 9_000, sent: 9_000, lastChange: 1),
        ]
        #expect(InterfaceCounters.rates(from: before, to: after, elapsed: 3) == [InterfaceRate(device: "en0", receive: 1_000, transmit: 500)])
        #expect(InterfaceCounters.rates(from: before, to: after, elapsed: 0).isEmpty)
    }

    @Test func memoryUsedIsAppWiredCompressedAndTagStorage() {
        let used = MemoryReading.usedBytes(
            pageSize: 16_384, internalPages: 1_000, purgeablePages: 100, wiredPages: 200, compressorPages: 300, tagStoragePages: 50
        )
        #expect(used == (900 + 200 + 300 + 50) * 16_384)
        // Purgeable pages beyond the anonymous ones leave no app memory.
        #expect(MemoryReading.usedBytes(
            pageSize: 4_096, internalPages: 10, purgeablePages: 20, wiredPages: 1, compressorPages: 0, tagStoragePages: 0
        ) == 4_096)
    }

    @Test func theBusiestProcessesComeFirst() {
        let second = machUnits(seconds: 1)
        func times(_ values: [Int32: UInt64]) -> ProcessTimes {
            values.mapValues { ProcessSample(cpuTime: $0) }
        }
        let before = times([1: 0, 2: 5 * second, 3: 9 * second, 4: 0, 5: 0])
        let after = times([
            1: second, // 1 s over 2 s: 50%
            2: 7 * second, // 2 s: 100%
            3: second, // went back: a reused pid, counted whole (50%)
            4: second, // ties with 1 and 3; the lower pid first
            6: 3 * second, // new: 150%
        ])
        let busiest = ProcessCPU.busiest(before: before, after: after, elapsed: 2, limit: 4)
        #expect(busiest.map(\.pid) == [6, 2, 1, 3])
        #expect(zip(busiest.map(\.percent), [150.0, 100, 50, 50]).allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(ProcessCPU.busiest(before: before, after: after, elapsed: 0, limit: 3).isEmpty)
    }

    @Test func diskBytesReadLikeDf() {
        let gib = 1_073_741_824.0
        let disk = DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 926 * gib, usedBytes: 801.4 * gib, freeBytes: 96 * gib)
        // 801.4 / 897.4 is 89.3%; df rounds up.
        #expect(disk.percent == 90)
        #expect(disk.size == "926G")
        #expect(disk.used == "801G")
        #expect(disk.free == "96G")
        #expect(DiskUsage(mountPoint: "/x", sizeBytes: 0, usedBytes: 0, freeBytes: 0).percent == 0)
    }

    @Test func dfSizesUsePowersOf1024() {
        #expect(Format.dfSize(0) == "0K")
        #expect(Format.dfSize(512 * 1_024) == "512K")
        #expect(Format.dfSize(935 * 1_048_576) == "935M")
        #expect(Format.dfSize(1.8 * 1_099_511_627_776) == "1.8T")
        #expect(Format.dfSize(98 * 1_073_741_824) == "98G")
        // A df figure parsed back prints the same.
        for figure in ["12K", "935M", "98G", "1.8T", "5.5G"] {
            #expect(Format.dfSize(Format.parseDfSize(figure) ?? 0) == figure)
        }
    }
}

/// The native sampler against this Mac's kernel.
@Suite struct LiveLocalTests {
    @Test func twoRoundsReadSaneValues() async throws {
        let sampler = LocalHostSampler()
        #expect(await sampler.sample(RoundRequest(processes: true)) == .baseline)
        try await Task.sleep(for: .seconds(1))
        let result = await sampler.sample(RoundRequest(processes: true))
        guard case let .reading(reading) = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        #expect((0 ... 100).contains(reading.cpuPercent))
        #expect(reading.cores == ProcessInfo.processInfo.activeProcessorCount)
        #expect(reading.kernel == "Darwin")
        #expect(reading.release.hasPrefix("macOS "))
        #expect(!reading.hostname.isEmpty)
        #expect(reading.uptimeSeconds > 0 && reading.uptimeSeconds < 10 * 365 * 86_400)
        #expect(reading.load1 >= 0 && reading.load5 >= 0 && reading.load15 >= 0)

        var memorySize: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        #expect(sysctlbyname("hw.memsize", &memorySize, &size, nil, 0) == 0)
        #expect(reading.memoryTotalBytes == Double(memorySize))
        #expect(reading.memoryUsedBytes > 0 && reading.memoryUsedBytes <= reading.memoryTotalBytes)
        #expect(reading.swapUsedBytes >= 0 && reading.swapUsedBytes <= reading.swapTotalBytes)

        let disk = try #require(reading.disks.first)
        #expect(disk.mountPoint == "/System/Volumes/Data")
        #expect((0 ... 100).contains(disk.percent))
        #expect(disk.usedBytes > 0 && disk.usedBytes <= disk.sizeBytes)

        #expect((reading.receiveBytesPerSecond ?? -1) >= 0)
        #expect((reading.transmitBytesPerSecond ?? -1) >= 0)

        // This user's processes are visible, the test runner among them.
        #expect((1 ... LocalHostSampler.processLimit).contains(reading.topProcesses.count))
        #expect(reading.topProcesses.allSatisfy { $0.cpuPercent >= 0 && !$0.command.isEmpty && !$0.user.isEmpty })
        let shares = reading.topProcesses.map(\.cpuPercent)
        #expect(shares == shares.sorted(by: >))
    }

    @Test func readingThisMacStartsNoProcess() async throws {
        let commands = Recorder()
        let launches = Recorder()
        // The runner serves remote hosts; This Mac must never call it.
        let sampler = HostSamplers.make(for: .thisMac) { _ in
            { command in
                commands.record(command)
                return ""
            }
        }
        try await ProcessRunner.$launchObserver.withValue({ launches.record($0) }) {
            #expect(await sampler.sample(RoundRequest(processes: false)) == .baseline)
            try await Task.sleep(for: .milliseconds(300))
            let result = await sampler.sample(RoundRequest(processes: true))
            guard case .reading = result else {
                Issue.record("the second round must read, got \(result)")
                return
            }
            _ = await sampler.sample(RoundRequest(processes: false))
            _ = await sampler.sample(RoundRequest(processes: true))
        }
        #expect(commands.all.isEmpty)
        #expect(launches.all.isEmpty)

        // The observer does see a process that is started.
        await ProcessRunner.$launchObserver.withValue({ launches.record($0) }) {
            _ = await CommandRunner.local()("true")
        }
        #expect(launches.all == ["/bin/sh"])
    }

    @Test func networkCountersNeverGoBackwards() async throws {
        let source = LiveLocalSource()
        var last = source.interfaceCounters()
        var totals: [String: UInt64] = [:]
        for _ in 0 ..< 5 {
            try await Task.sleep(for: .milliseconds(200))
            let now = source.interfaceCounters()
            for (device, counters) in now {
                guard let then = last[device], let moved = counters.bytes(since: then) else { continue }
                // A counter read backwards as a wrap would show up as
                // gigabytes within 200 ms.
                #expect(moved.received < 1 << 31 && moved.sent < 1 << 31, "\(device)")
                let total = totals[device, default: 0]
                totals[device] = total + moved.received + moved.sent
                #expect(totals[device, default: 0] >= total)
            }
            last = now
        }
        #expect(totals.keys.contains("lo0"))
    }

    @Test func theNativeReadingMatchesMachineStatusOnThisMac() async throws {
        // MachineStatus's Darwin script through the shell, as This Mac was
        // read before, next to the native sampler.
        let remote = RemoteHostSampler(runner: CommandRunner.local())
        let local = LocalHostSampler()
        _ = await remote.sample(RoundRequest(processes: false))
        _ = await local.sample(RoundRequest(processes: false))
        try await Task.sleep(for: .seconds(1))
        guard case let .reading(old) = await remote.sample(RoundRequest(processes: false)),
              case let .reading(new) = await local.sample(RoundRequest(processes: false))
        else {
            Issue.record("both second rounds must read")
            return
        }
        #expect(new.hostname == old.hostname)
        #expect(new.release == old.release)
        #expect(new.kernel == old.kernel)
        #expect(new.cores == old.cores)
        #expect(new.memoryTotalBytes == old.memoryTotalBytes)
        #expect(abs(new.swapTotalBytes - old.swapTotalBytes) < 65_536)
        // Under load the shell round can end seconds after the native one.
        #expect(abs(new.uptimeSeconds - old.uptimeSeconds) < 5 + abs(new.date.timeIntervalSince(old.date)))
        #expect(new.disks.map(\.mountPoint) == old.disks.map(\.mountPoint))
        for (native, df) in zip(new.disks, old.disks) {
            #expect(native.size == df.size)
            // df's figures have two or three digits, and the disk moves
            // between the two readings.
            #expect(abs(native.usedBytes - df.usedBytes) <= max(df.usedBytes * 0.02, 1_073_741_824), "\(native.used) vs \(df.used)")
            #expect(abs(native.freeBytes - df.freeBytes) <= max(df.freeBytes * 0.02, 1_073_741_824), "\(native.free) vs \(df.free)")
            #expect(abs(native.percent - df.percent) <= 1)
        }
    }
}
