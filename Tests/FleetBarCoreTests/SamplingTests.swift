import FleetBarCore
import Foundation
import MachineStatus
import Testing

/// A Linux server that answers the monitor script with canned /proc
/// readings, two seconds apart by its own clock, and FleetBar's probe
/// with `probeOutput` when the command carries it.
actor FakeLinuxServer {
    private var rounds = 0
    private(set) var commands: [String] = []
    var down = false
    var probeOutput = ""

    init(probeOutput: String = "") {
        self.probeOutput = probeOutput
    }

    func setDown(_ value: Bool) {
        down = value
    }

    func setProbeOutput(_ value: String) {
        probeOutput = value
    }

    func respond(to command: String) -> String {
        commands.append(command)
        if down { return "" }
        if command.contains("nvidia-smi") { return "no nvidia-smi\n" }
        guard command.contains("RAYON_KERNEL") else { return "" }
        defer { rounds += 1 }
        let monitor = Self.output(round: rounds % 2) + "\n"
        return command.contains("<<<FLEETBAR-PROBE>>>") ? monitor + "<<<FLEETBAR-PROBE>>>\n" + probeOutput : monitor
    }

    private static func output(round: Int) -> String {
        let step = UInt64(round)
        // Per round: 100 user + 50 system + 100 idle jiffies, so 60% busy.
        let user = 100 + 100 * step, system = 50 + 50 * step, idle = 1_000 + 100 * step
        let rx = 100_000 + 200_000 * Int(step), tx = 50_000 + 100_000 * Int(step)
        return """
        <<<RAYON-SECTION:platform>>>
        Linux
        <<<RAYON-SECTION:uptime>>>
        \(1_000 + 2 * round).00 2000.00
        <<<RAYON-SECTION:cpu>>>
        cpu  \(user) 0 \(system) \(idle) 0 0 0 0 0 0
        cpu0 \(user / 2) 0 \(system / 2) \(idle / 2) 0 0 0 0 0 0
        cpu1 \(user / 2) 0 \(system / 2) \(idle / 2) 0 0 0 0 0 0
        <<<RAYON-SECTION:ncpu>>>
        <<<RAYON-SECTION:net>>>
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo: \(rx * 9) 10 0 0 0 0 0 0 \(tx * 9) 10 0 0 0 0 0 0
          ens4: \(rx) 100 0 0 0 0 0 0 \(tx) 50 0 0 0 0 0 0
        tailscale0: \(rx) 5 0 0 0 0 0 0 \(tx) 5 0 0 0 0 0 0
        <<<RAYON-SECTION:mem>>>
        MemTotal:       16384000 kB
        MemFree:         4096000 kB
        MemAvailable:    8192000 kB
        Buffers:          100000 kB
        Cached:          2000000 kB
        SwapTotal:       2097152 kB
        SwapFree:        1048576 kB
        <<<RAYON-SECTION:df>>>
        Filesystem     1024-blocks      Used Available Capacity Mounted on
        /dev/root        101444880  41000000  60428496      41% /
        tmpfs              8192000         0   8192000       0% /dev/shm
        /dev/sda15          106858      6186    100672       6% /boot/efi
        <<<RAYON-SECTION:loadavg>>>
        0.50 0.40 0.30 1/200 12345
        <<<RAYON-SECTION:procs-cpu>>>
          PID USER     %CPU %MEM   RSS COMMAND
          100 alice    50.0  1.0  1000 python3
          200 bob      20.0  2.0  2000 node
          300 root     10.0  0.5   500 dockerd
          400 root      5.0  0.1   100 sshd
        <<<RAYON-SECTION:procs-mem>>>
          PID USER     %CPU %MEM   RSS COMMAND
          200 bob      20.0  2.0  2000 node
        <<<RAYON-SECTION:hostname>>>
        test-vm
        <<<RAYON-SECTION:os-release>>>
        PRETTY_NAME="Ubuntu 24.04 LTS"
        """
    }
}

@Suite struct SamplingTests {
    @Test func twoRoundsOfALinuxServerDeriveTheReading() async throws {
        let server = FakeLinuxServer()
        let runner: ServerStatusSampler.Runner = { await server.respond(to: $0) }
        let sampler = ServerStatusSampler()
        var cores: Int?

        #expect(await sampleRound(sampler, cores: &cores, runner: runner) == .baseline)
        let result = await sampleRound(sampler, cores: &cores, runner: runner)
        guard case let .reading(reading) = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        #expect(reading.hostname == "test-vm")
        #expect(reading.release == "Ubuntu 24.04 LTS")
        #expect(reading.kernel == "Linux")
        #expect(abs(reading.cpuPercent - 60) < 0.01)
        #expect(reading.cores == 2)
        #expect(reading.load1 == 0.5)
        #expect(reading.load15 == 0.3)
        #expect(reading.loadPerCore == 0.25)
        // MemAvailable is half of MemTotal; kB become bytes.
        #expect(reading.memoryTotalBytes == 16_384_000 * 1_024)
        #expect(reading.memoryUsedBytes == 8_192_000 * 1_024)
        #expect(reading.swapTotalBytes == 2_097_152 * 1_024)
        #expect(reading.swapUsedBytes == 1_048_576 * 1_024)
        // ens4 only: loopback and the Tailscale tunnel are left out.
        #expect(reading.receiveBytesPerSecond == 100_000)
        #expect(reading.transmitBytesPerSecond == 50_000)
        #expect(reading.disks.map(\.mountPoint) == ["/"])
        #expect(reading.disks.first?.percent == 41)
        #expect(reading.topProcesses.map(\.command) == ["python3", "node", "dockerd"])
        #expect(reading.topProcesses.first?.cpuPercent == 50)
        #expect(reading.uptimeSeconds == 1_002)
    }

    @Test func anEmptyRoundStartsTheConnectionOver() async {
        let server = FakeLinuxServer()
        let runner: ServerStatusSampler.Runner = { await server.respond(to: $0) }
        let sampler = ServerStatusSampler()
        var cores: Int?
        #expect(await sampleRound(sampler, cores: &cores, runner: runner) == .baseline)
        guard case .reading = await sampleRound(sampler, cores: &cores, runner: runner) else {
            Issue.record("expected a reading")
            return
        }
        #expect(cores == 2)

        await server.setDown(true)
        #expect(await sampleRound(sampler, cores: &cores, runner: runner) == .empty)
        #expect(cores == nil)

        // Back up: counters from before the outage are not differenced.
        await server.setDown(false)
        #expect(await sampleRound(sampler, cores: &cores, runner: runner) == .baseline)
    }

    @Test func oneSamplingReportsUnreachableHosts() async {
        let hosts = [HostEntry(name: "Down", ssh: "down"), HostEntry(name: "Fake", ssh: "fake")]
        let results = await OneshotSampler.sample(hosts, interval: .milliseconds(10)) { host in
            guard host.name != "Down" else { return RemoteHostSampler { _ in "" } }
            let server = FakeLinuxServer()
            return RemoteHostSampler { await server.respond(to: $0) }
        }
        let now = Date()
        let snapshot = OneshotSampler.snapshot(hosts, results: results, now: now, maxAge: 120, processes: false)
        #expect(!snapshot.appRunning)
        #expect(snapshot.hosts.map(\.name) == ["Down", "Fake"])
        #expect(snapshot.hosts.map(\.source) == [.oneshot, .oneshot])
        let down = snapshot.hosts[0]
        #expect(!down.reachable && down.stale && down.sampledAt == nil && down.cpu == nil)
        let fake = snapshot.hosts[1]
        #expect(fake.reachable && !fake.stale)
        #expect(fake.kind == .linux)
        #expect(fake.cpu?.percent == 60)
        #expect(fake.cores?.logical == 2)
        #expect(fake.memory?.totalBytes == Int64(16_384_000 * 1_024))
        #expect(fake.network?.rxBytesPerSecond == 100_000)
        #expect(fake.disks?.map(\.mount) == ["/"])
    }

    @Test func anUnreachableHostsEntryLeavesOutWhatItCouldNotReport() throws {
        let snapshot = OneshotSampler.snapshot([HostEntry(name: "Down", ssh: "down")], results: [.empty], now: Date(), maxAge: 120, processes: true)
        let data = try FleetSnapshot.encoder(pretty: false).encode(snapshot.hosts[0])
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["name", "ssh", "reachable", "consecutiveFailures", "source", "stale"])
    }
}

/// End to end against this Mac: the real monitor script through the real
/// local runner.
@Suite struct LocalMacTests {
    @Test func twoRoundsOnThisMacReadAStatus() async throws {
        let sampler = ServerStatusSampler()
        let runner = CommandRunner.local()
        #expect(await sampler.sample(with: runner) == .baseline)
        try await Task.sleep(for: .seconds(1))
        guard case let .status(status) = await sampler.sample(with: runner) else {
            Issue.record("the second round must read a status")
            return
        }
        #expect(!status.system.hostname.isEmpty)
        #expect(status.memory.memTotal > 0)
        #expect(sampler.kernelName == "Darwin")
    }

    @Test func theDerivedReadingOfThisMac() async throws {
        let sampler = ServerStatusSampler()
        let runner = CommandRunner.local()
        var cores: Int?
        #expect(await sampleRound(sampler, cores: &cores, runner: runner) == .baseline)
        try await Task.sleep(for: .seconds(1))
        guard case let .reading(reading) = await sampleRound(sampler, cores: &cores, runner: runner) else {
            Issue.record("the second round must read")
            return
        }
        #expect(reading.kernel == "Darwin")
        #expect((reading.cores ?? 0) == ProcessInfo.processInfo.activeProcessorCount)
        #expect((0 ... 100).contains(reading.cpuPercent))
        #expect(reading.memoryTotalBytes == Double(ProcessInfo.processInfo.physicalMemory))
        #expect(reading.memoryUsedBytes > 0)
        #expect(reading.disks.first?.mountPoint == "/System/Volumes/Data")
        #expect(reading.receiveBytesPerSecond != nil)
        #expect(reading.release.hasPrefix("macOS"))
    }
}
