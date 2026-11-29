import FleetBarCore
import Foundation
import Testing

@Suite struct CoreLevelTests {
    /// `for l in 0 1 2; do sysctl hw.perflevel$l; done` on an M5 Pro.
    private let m5Pro = """
    hw.perflevel0.physicalcpu: 6
    hw.perflevel0.physicalcpu_max: 6
    hw.perflevel0.logicalcpu: 6
    hw.perflevel0.logicalcpu_max: 6
    hw.perflevel0.l1icachesize: 196608
    hw.perflevel0.cpusperl2: 6
    hw.perflevel0.name: Super
    hw.perflevel1.physicalcpu: 12
    hw.perflevel1.logicalcpu: 12
    hw.perflevel1.name: Performance
    """

    @Test func theLevelsComeFastestFirstAndTheCoresSlowestFirst() {
        let levels = CoreLevels.parse(m5Pro)
        #expect(levels == [CoreLevel(name: "Super", logicalCores: 6), CoreLevel(name: "Performance", logicalCores: 12)])
        #expect(levels.map(\.kind) == [.super, .performance])
        // cpu0-11 are the Performance cluster, cpu12-17 the Super one.
        let kinds = CoreLevels.kinds(levels)
        #expect(kinds == Array(repeating: .performance, count: 12) + Array(repeating: .super, count: 6))
    }

    @Test func anM1HasItsEfficiencyCoresFirst() {
        let text = """
        hw.perflevel0.logicalcpu: 4
        hw.perflevel0.name: Performance
        hw.perflevel1.logicalcpu: 4
        hw.perflevel1.name: Efficiency
        """
        #expect(CoreLevels.kinds(CoreLevels.parse(text)) == [.efficiency, .efficiency, .efficiency, .efficiency, .performance, .performance, .performance, .performance])
    }

    @Test func oneLevelOrBrokenLinesTellNothingApart() {
        // An Intel Mac has a single level.
        #expect(CoreLevels.parse("hw.perflevel0.logicalcpu: 8\nhw.perflevel0.name: Performance").isEmpty)
        #expect(CoreLevels.parse("").isEmpty)
        #expect(CoreLevels.parse("sysctl: unknown oid 'hw.perflevel2'\nhw.perflevel0.name: Super\nhw.perflevelX.logicalcpu: 3").isEmpty)
        // A level without cores is left out.
        #expect(CoreLevels.parse("hw.perflevel0.name: Super\nhw.perflevel0.logicalcpu: 0\nhw.perflevel1.name: Performance\nhw.perflevel1.logicalcpu: 4").isEmpty)
    }

    @Test func theUseOfEachKindIsTheMeanOfItsCores() {
        let kinds: [CoreKind] = [.efficiency, .efficiency, .performance]
        #expect(CoreLevels.usage(of: .efficiency, coreUsage: [10, 30, 90], kinds: kinds) == 20)
        #expect(CoreLevels.usage(of: .performance, coreUsage: [10, 30, 90], kinds: kinds) == 90)
        #expect(CoreLevels.usage(of: .super, coreUsage: [10, 30, 90], kinds: kinds) == nil)
        // Kinds that do not match the cores say nothing.
        #expect(CoreLevels.usage(of: .efficiency, coreUsage: [10, 30], kinds: kinds) == nil)
    }

    @Test func aReadingUsesTheKindsOnlyWhenTheyCoverEveryCore() {
        var reading = HostReading(
            hostname: "h", release: "r", kernel: "Darwin", uptimeSeconds: 1, cpuPercent: 1, cores: 3,
            load1: 0, load5: 0, load15: 0, memoryUsedBytes: 0, memoryTotalBytes: 1, swapUsedBytes: 0, swapTotalBytes: 0,
            disks: [], receiveBytesPerSecond: nil, transmitBytesPerSecond: nil, topProcesses: [], date: Date(),
            coreUsage: [1, 2, 3]
        )
        reading.coreLevels = [CoreLevel(name: "Performance", logicalCores: 1), CoreLevel(name: "Efficiency", logicalCores: 2)]
        #expect(reading.coreKinds == [.efficiency, .efficiency, .performance])
        reading.coreUsage = []
        #expect(reading.coreKinds.isEmpty)
    }
}

@Suite struct DiskStatsTests {
    /// /proc/diskstats with a partitioned NVMe and SATA disk, a loop device
    /// and an LVM volume.
    private let diskstats = """
       7       0 loop0 54 0 2152 11 0 0 0 0 0 28 11 0 0 0 0 0 0
     259       0 nvme0n1 120434 31205 9614026 30123 503421 285732 23843576 412345 0 382340 451234 0 0 0 0 0 0
     259       1 nvme0n1p1 120000 31205 9600000 30000 503000 285000 23840000 412000 0 382000 451000 0 0 0 0 0 0
       8       0 sda 2000 0 40000 100 1000 0 80000 200 0 300 300 0 0 0 0
       8       1 sda1 1990 0 39000 100 990 0 79000 200 0 300 300 0 0 0 0
     253       0 dm-0 100 0 2000 1 100 0 2000 1 0 2 2 0 0 0 0
      11       0 sr0 3 0 8 0 0 0 0 0 0 1 1 0 0 0 0
    """

    @Test func linuxCountsWholeDisksOnly() throws {
        let counters = try #require(DiskStats.parseLinux(diskstats))
        #expect(counters.read == (9_614_026 + 40_000) * 512)
        #expect(counters.written == (23_843_576 + 80_000) * 512)
        #expect(DiskStats.parseLinux("   7 0 loop0 54 0 2152 11 0 0 0 0 0 28 11") == nil)
        #expect(DiskStats.parseLinux("") == nil)
    }

    /// `ioreg -r -d 1 -w 0 -c IOBlockStorageDriver`: an empty card reader,
    /// the internal SSD and a disk image.
    private let ioreg = """
    +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000a01, registered, matched, active, busy 0 (0 ms), retain 6>
        {
          "Statistics" = {"Operations (Write)"=0,"Latency Time (Write)"=0,"Bytes (Read)"=0,"Errors (Write)"=0,"Bytes (Write)"=0,"Operations (Read)"=0}
        }
    +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000a02, registered, matched, active, busy 0 (82 ms), retain 8>
        {
          "Statistics" = {"Operations (Write)"=216104682,"Latency Time (Write)"=0,"Bytes (Read)"=2493625782272,"Errors (Write)"=0,"Total Time (Read)"=23412778875128,"Bytes (Write)"=4908046352384,"Operations (Read)"=208586600,"Retries (Write)"=0}
        }
    | "Statistics" = {"Bytes (Read)"=1842176,"Bytes (Write)"=4096}
    """

    @Test func aMacSumsItsBlockStorageDrivers() throws {
        let counters = try #require(DiskStats.parseIOReg(ioreg))
        #expect(counters.read == 2_493_625_782_272 + 1_842_176)
        #expect(counters.written == 4_908_046_352_384 + 4_096)
        #expect(DiskStats.parseIOReg("+-o IOBlockStorageDriver  <class IOBlockStorageDriver>") == nil)
    }

    @Test func ratesAreTakenBetweenTwoReadings() throws {
        let io = try #require(DiskIO.between(DiskCounters(read: 1_000, written: 5_000), DiskCounters(read: 7_000, written: 5_000), elapsed: 3))
        #expect(io.readBytesPerSecond == 2_000)
        #expect(io.writeBytesPerSecond == 0)
        #expect(io.totalRead == 7_000 && io.totalWritten == 5_000)
        // A counter that went back (a disk ejected) is no activity.
        let ejected = try #require(DiskIO.between(DiskCounters(read: 9_000, written: 9_000), DiskCounters(read: 1_000, written: 9_300), elapsed: 3))
        #expect(ejected.readBytesPerSecond == 0 && ejected.writeBytesPerSecond == 100)
        #expect(DiskIO.between(DiskCounters(read: 0, written: 0), DiskCounters(read: 1, written: 1), elapsed: 0) == nil)
    }

    @Test func aServerReportsItsDiskRatesAndReadsTheRestOnce() async throws {
        let server = FakeLinuxServer(probeOutput: "<<<FB:disk>>>\n 8 0 sda 1 0 1000 0 1 0 2000 0 0 0 0\n<<<FB:net>>>\nens4 198.51.100.5/24\n")
        let sampler = RemoteHostSampler { await server.respond(to: $0) }
        #expect(await sampler.sample(RoundRequest(processes: true)) == .baseline)
        guard case let .reading(first) = await sampler.sample(RoundRequest(processes: true)) else {
            Issue.record("expected a reading")
            return
        }
        // The first counters are the baseline.
        #expect(first.diskIO == nil)
        #expect(first.primaryInterface == PrimaryInterface(name: "ens4", isUp: true, localAddress: "198.51.100.5"))
        #expect(first.coreLevels.isEmpty)
        await server.setProbeOutput("<<<FB:disk>>>\n 8 0 sda 1 0 3000 0 1 0 2000 0 0 0 0\n")
        guard case let .reading(second) = await sampler.sample(RoundRequest(processes: true)) else {
            Issue.record("expected a reading")
            return
        }
        let io = try #require(second.diskIO)
        #expect(io.totalRead == 3_000 * 512 && io.totalWritten == 2_000 * 512)
        #expect(io.readBytesPerSecond > 0 && io.writeBytesPerSecond == 0)
        // The interface stays known without asking again.
        #expect(second.primaryInterface?.localAddress == "198.51.100.5")
        let probes = await server.commands.filter { $0.contains("<<<FLEETBAR-PROBE>>>") }
        #expect(probes.count == 3)
        #expect(probes.prefix(2).allSatisfy { $0.contains("ip -o -4 route show default") })
        #expect(!probes[2].contains("ip -o -4 route show default") && !probes[2].contains("perflevel"))
    }
}

@Suite struct BatteryTests {
    @Test func chargingOnTheAdapter() throws {
        let battery = try #require(BatteryReading.reading(
            powerSource: [
                "Type": "InternalBattery", "Current Capacity": 33, "Max Capacity": 100,
                "Power Source State": "AC Power", "Is Charging": true, "Is Charged": false,
                "Time to Full Charge": 148, "Time to Empty": 0,
            ],
            smartBattery: ["IsCharging": true, "CycleCount": 391, "BatteryData": ["DesignCapacity": 6_249, "NominalChargeCapacity": 5_515]]
        ))
        #expect(battery == BatteryReading(level: 0.33, onAC: true, isCharging: true, isCharged: false, minutesRemaining: 148, health: 88, cycles: 391))
    }

    @Test func onBatteryWhileMacOSStillEstimates() throws {
        let source: [String: Any] = [
            "Type": "InternalBattery", "Current Capacity": 80, "Max Capacity": 100,
            "Power Source State": "Battery Power", "Is Charging": false, "Time to Empty": -1,
        ]
        let estimating = try #require(BatteryReading.reading(powerSource: source, smartBattery: nil))
        #expect(estimating.level == 0.8 && !estimating.onAC && !estimating.isCharging)
        #expect(estimating.minutesRemaining == nil && estimating.health == nil && estimating.cycles == nil)
        var known = source
        known["Time to Empty"] = 225
        #expect(BatteryReading.reading(powerSource: known, smartBattery: nil)?.minutesRemaining == 225)
    }

    @Test func healthPrefersTheRawCapacityAndNeverPassesAHundred() {
        let source: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 100, "Power Source State": "AC Power", "Is Charged": true]
        let raw = BatteryReading.reading(powerSource: source, smartBattery: ["AppleRawMaxCapacity": 4_500, "DesignCapacity": 5_000, "NominalChargeCapacity": 4_900])
        #expect(raw?.health == 90)
        #expect(raw?.isCharged == true && raw?.minutesRemaining == nil)
        let new = BatteryReading.reading(powerSource: source, smartBattery: ["NominalChargeCapacity": 5_100, "DesignCapacity": 5_000])
        #expect(new?.health == 100)
        // Optimised charging: the adapter is in, the registry says it holds.
        let holding = BatteryReading.reading(powerSource: source.merging(["Is Charging": true]) { $1 }, smartBattery: ["IsCharging": false])
        #expect(holding?.isCharging == false)
    }

    @Test func aUPSIsNotTheBattery() {
        #expect(BatteryReading.reading(powerSource: ["Type": "UPS", "Current Capacity": 50], smartBattery: nil) == nil)
        #expect(BatteryReading.reading(powerSource: ["Type": "InternalBattery"], smartBattery: nil) == nil)
    }
}

@Suite struct NetworkDetailTests {
    @Test func aServerNamesItsInterfaceAndAddress() {
        #expect(PrimaryInterface.parse("ens4 198.51.100.5/24") == PrimaryInterface(name: "ens4", isUp: true, localAddress: "198.51.100.5"))
        #expect(PrimaryInterface.parse("en0 192.0.2.20\n") == PrimaryInterface(name: "en0", isUp: true, localAddress: "192.0.2.20"))
        #expect(PrimaryInterface.parse("en0 ") == PrimaryInterface(name: "en0", isUp: true, localAddress: nil))
        #expect(PrimaryInterface.parse(" ") == nil)
    }

    @Test func latencyIsTheMeanRoundTripAndJitterItsMeanChange() throws {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func sample(_ offset: Double, _ trip: Double, answered: Bool = true) -> HistorySample {
            HistorySample(date: start.addingTimeInterval(offset), answered: answered, roundTrip: trip)
        }
        let summary = try #require(LatencySummary.of([sample(0, 0.10), sample(3, 0.14), sample(6, 0.12)]))
        #expect(abs(summary.latency - 0.12) < 1e-12)
        #expect(abs((summary.jitter ?? 0) - 0.03) < 1e-12)
        // A failed round (a 10 s timeout) breaks the chain and is not latency.
        let broken = try #require(LatencySummary.of([sample(0, 0.10), sample(3, 10, answered: false), sample(6, 0.30)]))
        #expect(abs(broken.latency - 0.2) < 1e-12)
        #expect(broken.jitter == nil)
        #expect(LatencySummary.of([sample(0, 10, answered: false)]) == nil)
    }
}

@Suite struct LocalDeviceTests {
    @Test func thisMacsDevicesAreReadWithoutAProcess() async throws {
        let launches = OSAllocatedUnfairLockBox()
        try await ProcessRunner.$launchObserver.withValue({ launches.record($0) }) {
            let sampler = LocalHostSampler()
            _ = await sampler.sample(RoundRequest(processes: false))
            try await Task.sleep(for: .milliseconds(300))
            guard let reading = await localReading(sampler, RoundRequest(processes: true)) else {
                Issue.record("expected a reading")
                return
            }
            // The first visible round already has a disk rate (over the
            // processes' warm-up) and the totals since boot.
            let io = try #require(reading.diskIO)
            #expect(io.totalRead > 0 && io.readBytesPerSecond >= 0)
            #expect(reading.primaryInterface != nil || reading.interfaces.allSatisfy { !$0.isPhysical })
            #if arch(arm64)
            #expect(reading.coreKinds.count == reading.coreUsage.count)
            #endif
            // A closed round reads none of it.
            let closed = try #require(await localReading(sampler, RoundRequest(processes: false)))
            #expect(closed.diskIO == nil && closed.battery == nil && closed.primaryInterface == nil && closed.gpus.isEmpty)
        }
        #expect(launches.all.isEmpty)
    }
}

/// A round of This Mac that reads. macOS refreshes the CPU tick counters
/// about once a second, so a round less than a second after the last one
/// can find them unchanged and come back as a baseline; the app's rounds
/// are seconds apart. Tries again every 0.3 s for up to three seconds.
func localReading(_ sampler: any HostSampler, _ request: RoundRequest) async -> HostReading? {
    for _ in 0 ..< 10 {
        if case let .reading(reading) = await sampler.sample(request) {
            return reading
        }
        try? await Task.sleep(for: .milliseconds(300))
    }
    return nil
}

/// Paths of started processes, from any thread.
private final class OSAllocatedUnfairLockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func record(_ path: String) {
        lock.withLock { paths.append(path) }
    }

    var all: [String] {
        lock.withLock { paths }
    }
}
