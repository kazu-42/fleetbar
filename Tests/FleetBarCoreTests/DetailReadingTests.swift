import FleetBarCore
import Foundation
import MachineStatus
import os
import Testing

// Fixture listings in the probes' formats. Names and paths are made up.

let linuxProcessListing = """
    PID USER     %CPU %MEM   RSS ELAPSED COMMAND
   4242 deploy+  98.5  2.1 431232    171 /usr/local/bin/node --enable-source-maps /srv/app/dist/server.js
    812 postgres 12.0  1.0 204800  86400 postgres: 16/main: checkpointer
   1337 www-data  3.5  0.2  40960   3600 nginx: worker process
      2 root      0.0  0.0      0 864000 [kthreadd]
   5000 deploy+   1.0  0.0   3000      1 ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-pcpu -ww
   5001 deploy+   0.0  0.0   1000      1 head -19
   4999 deploy+   0.0  0.0   2000      1 /bin/sh -c LC_ALL=C; export LC_ALL; echo '<<<FLEETBAR-PROBE>>>'; ps -eo
"""

let macProcessListing = """
  PID USER              %CPU %MEM    RSS        ELAPSED COMMAND
  611 _windowserver     22.4  0.9 610304    18-04:05:06 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer -daemon
 2210 alice             15.2  1.5 980000       02:03:04 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131.0.6778/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer) --type=renderer --lang=ja
    1 root               0.1  0.1  20480    18-04:06:00 /sbin/launchd
 3333 alice              0.0  0.0   1024          00:01 /bin/ps -Ao pid,user,pcpu,pmem,rss,etime,command -r
"""

let ioregListing = """
+-o AGXAcceleratorG17X  <class AGXAcceleratorG17X, id 0x100000734, registered, matched, active, busy 0 (8093 ms), retain 132>
    {
      "IOClass" = "AGXAcceleratorG17X"
      "PerformanceStatistics" = {"In use system memory (driver)"=0,"Alloc system memory"=6274564096,"Tiler Utilization %"=1,"recoveryCount"=0,"Renderer Utilization %"=2,"Device Utilization %"=3,"In use system memory"=872546304}
      "model" = "Apple M5 Pro"
      "gpu-core-count" = 20
      "CommandQueueCount" = 5
    }
+-o SomeOtherAccelerator  <class SomeOtherAccelerator, id 0x1000007, registered>
    {
      "IOClass" = "SomeOtherAccelerator"
    }
"""

@Suite struct ProcessNameTests {
    /// Command line, comm, the name shown.
    static let cases: [(String, String, String)] = [
        // Node renames its main thread; the command line names the program.
        ("/usr/local/bin/node /srv/app/server.js --port 3000", "MainThread", "node"),
        ("[kworker/u8:2-events_unbound]", "kworker/u8:2-ev", "kworker/u8:2-events_unbound"),
        (
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131.0/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer) --type=renderer",
            "",
            "Google Chrome Helper (Renderer)"
        ),
        ("/Applications/Safari.app/Contents/MacOS/Safari", "", "Safari"),
        ("sshd: alice@pts/0", "sshd", "sshd"),
        ("postgres: 16/main: checkpointer", "postgres", "postgres"),
        ("-zsh", "zsh", "zsh"),
        ("python3 -m http.server 8000", "python3", "python3"),
        ("", "/usr/libexec/logd", "logd"),
        ("", "launchd", "launchd"),
    ]

    @Test(arguments: cases)
    func namesComeFromTheCommandLine(commandLine: String, comm: String, name: String) {
        #expect(ProcessName.display(commandLine: commandLine, comm: comm) == name)
    }

    @Test func nothingAtAllIsAQuestionMark() {
        #expect(ProcessName.display(commandLine: nil, comm: nil) == "?")
    }
}

@Suite struct ProcessListParserTests {
    @Test func linuxListingsKeepTheCommandLine() throws {
        let rows = ProcessListParser.parse(linuxProcessListing)
        // The probe's own ps, head and shell are left out.
        #expect(rows.map(\.pid) == [4242, 812, 1337, 2])
        let node = try #require(rows.first)
        #expect(node.command == "node")
        #expect(node.user == "deploy+")
        #expect(node.cpuPercent == 98.5)
        #expect(node.memoryPercent == 2.1)
        #expect(node.residentBytes == Double(431_232 * 1_024))
        #expect(node.elapsedSeconds == 171)
        #expect(node.commandLine == "/usr/local/bin/node --enable-source-maps /srv/app/dist/server.js")
        #expect(rows.map(\.command) == ["node", "postgres", "nginx", "kthreadd"])
    }

    @Test func macListingsKeepSpacesInPaths() throws {
        let rows = ProcessListParser.parse(macProcessListing)
        #expect(rows.map(\.pid) == [611, 2210, 1])
        #expect(rows.map(\.command) == ["WindowServer", "Google Chrome Helper (Renderer)", "launchd"])
        #expect(rows[0].user == "_windowserver")
        let windowServerAge: Double = 18 * 86_400 + 4 * 3_600 + 5 * 60 + 6
        let chromeAge: Double = 2 * 3_600 + 3 * 60 + 4
        #expect(rows[0].elapsedSeconds == windowServerAge)
        #expect(rows[1].elapsedSeconds == chromeAge)
        #expect(rows[1].residentBytes == Double(980_000 * 1_024))
        #expect(rows[1].commandLine?.hasSuffix("--type=renderer --lang=ja") == true)
    }

    @Test(arguments: [("171", 171.0), ("00:01", 1), ("01:02", 62), ("03:04:05", 11_045), ("2-03:04:05", 183_845)])
    func elapsedTimes(text: String, seconds: Double) {
        #expect(ProcessListParser.parseElapsed(Substring(text)) == seconds)
    }

    @Test func garbageIsNoProcess() {
        #expect(ProcessListParser.parse("").isEmpty)
        #expect(ProcessListParser.parse("no ps here\n1 2 3").isEmpty)
        #expect(ProcessListParser.parse("  PID USER %CPU %MEM RSS ELAPSED COMMAND\nabc x y z w v cmd").isEmpty)
    }
}

@Suite struct AppleGPUTests {
    @Test func ioregListsTheGPUWithItsStatistics() throws {
        let gpus = AppleGPU.parse(ioregListing)
        #expect(gpus.count == 1)
        let gpu = try #require(gpus.first)
        #expect(gpu.name == "Apple M5 Pro")
        #expect(gpu.vendor == .apple)
        #expect(gpu.coreCount == 20)
        #expect(gpu.deviceUtilization == 3)
        #expect(gpu.rendererUtilization == 2)
        #expect(gpu.tilerUtilization == 1)
        #expect(gpu.memoryUsedBytes == 872_546_304)
        #expect(gpu.memoryLimitBytes == 6_274_564_096)
    }

    @Test func theProbesFilteredLinesAreEnough() {
        // The remote probe greps ioreg down to these lines.
        let filtered = ioregListing.split(separator: "\n").filter {
            $0.hasPrefix("+-o") || $0.contains("\"PerformanceStatistics\" = ") || $0.contains("\"model\" = ") || $0.contains("\"gpu-core-count\" = ")
        }.joined(separator: "\n")
        #expect(AppleGPU.parse(filtered) == AppleGPU.parse(ioregListing))
    }

    @Test func noAcceleratorMeansNoGPU() {
        #expect(AppleGPU.parse("").isEmpty)
        #expect(AppleGPU.parse("+-o Foo  <class Foo>\n  \"model\" = \"Foo\"").isEmpty)
    }

    @Test func thisMacReportsItsGPU() throws {
        // Apple silicon always has one.
        let gpu = try #require(AppleGPU.current().first)
        #expect(gpu.vendor == .apple)
        #expect((0 ... 100).contains(gpu.deviceUtilization ?? -1))
        #expect((gpu.memoryUsedBytes ?? 0) > 0)
    }
}

@Suite struct RemoteProbeTests {
    private let probe = """
    <<<FB:cpu>>>
    \(linuxProcessListing)
    <<<FB:mem>>>
        PID USER     %CPU %MEM   RSS ELAPSED COMMAND
        812 postgres 12.0  1.0 904800  86400 postgres: 16/main: checkpointer
       4242 deploy+  98.5  2.1 431232    171 /usr/local/bin/node /srv/app/dist/server.js

    """

    @Test func theProbeFollowsTheMonitorScriptInTheSameCommand() async throws {
        let server = FakeLinuxServer(probeOutput: probe)
        let sampler = RemoteHostSampler { await server.respond(to: $0) }
        #expect(await sampler.sample(RoundRequest(processes: true, detail: true)) == .baseline)
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: true, detail: true)) else {
            Issue.record("expected a reading")
            return
        }
        // MachineStatus still read its sections.
        #expect(reading.hostname == "test-vm")
        #expect(abs(reading.cpuPercent - 60) < 0.01)
        #expect(reading.coreUsage.count == 2)
        #expect(reading.cpuBreakdown?.ioWait != nil)
        // The processes come from the probe, named from their command lines.
        #expect(reading.topProcesses.map(\.command) == ["node", "postgres", "nginx"])
        let table = try #require(reading.processTable)
        #expect(table.allUsers)
        #expect(table.byMemory.map(\.pid) == [812, 4242])
        #expect(table.byMemory.first?.residentBytes == Double(904_800 * 1_024))
        // One command per round carried the probe; the GPU probe ran alone.
        let commands = await server.commands
        #expect(commands.filter { $0.contains("RAYON_KERNEL") }.allSatisfy { $0.contains("<<<FLEETBAR-PROBE>>>") })
        #expect(commands.filter { $0.contains("nvidia-smi") }.allSatisfy { !$0.contains("<<<FLEETBAR-PROBE>>>") })
    }

    @Test func closedRoundsSendNoProbe() async {
        let server = FakeLinuxServer(probeOutput: probe)
        let sampler = RemoteHostSampler { await server.respond(to: $0) }
        _ = await sampler.sample(RoundRequest(processes: false))
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: false)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(await server.commands.allSatisfy { !$0.contains("<<<FLEETBAR-PROBE>>>") })
        // MachineStatus's own list, with Linux's thread names.
        #expect(reading.topProcesses.map(\.command) == ["python3", "node", "dockerd"])
    }

    @Test func aFailedProbeLeavesMachineStatusReading() async {
        let server = FakeLinuxServer(probeOutput: "")
        let sampler = RemoteHostSampler { await server.respond(to: $0) }
        _ = await sampler.sample(RoundRequest(processes: true))
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: true)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(reading.topProcesses.map(\.command) == ["python3", "node", "dockerd"])
    }

    @Test func theCardProbeListsOnlyTheBusiestAndTheDetailProbeMore() {
        let card = RemoteProbeScripts.card
        let detail = RemoteProbeScripts.detail
        #expect(card.contains("--sort=-pcpu") && card.contains("args") && !card.contains("--sort=-rss") && !card.contains("command -m"))
        #expect(detail.contains("--sort=-rss") && detail.contains("command -m"))
        // The popover shows the GPU and the disks too.
        for script in [card, detail] {
            #expect(script.contains("ioreg -r -d 1 -w 0 -c IOAccelerator"))
            #expect(script.contains("ioreg -r -d 1 -w 0 -c IOBlockStorageDriver") && script.contains("cat /proc/diskstats"))
            // What never changes is read only in a connection's first probe.
            #expect(!script.contains("perflevel") && !script.contains("route"))
        }
        let first = RemoteProbeScripts.first
        #expect(first.contains("sysctl hw.perflevel$l") && first.contains("route -n get default") && first.contains("ip -o -4 route show default"))
        // One line, so csh can take it inside quotes.
        #expect(!card.contains("\n") && !detail.contains("\n") && !first.contains("\n"))
    }
}

@Suite struct LocalDetailTests {
    /// A Mac that counts its ps listings and GPU reads.
    private final class CountingMac: LocalSource {
        var clock = 100.0
        var listings = 0
        var gpuReads = 0

        func cpuTicks() -> CPUTicks? {
            let ticks = clock * 400
            return CPUTicks(user: UInt32(ticks * 0.3), system: UInt32(ticks * 0.1), idle: UInt32(ticks * 0.6), nice: 0)
        }

        func coreTicks() -> [CPUTicks] {
            let ticks = clock * 100
            return [
                CPUTicks(user: UInt32(ticks * 0.9), system: 0, idle: UInt32(ticks * 0.1), nice: 0),
                CPUTicks(user: 0, system: 0, idle: UInt32(ticks), nice: 0),
            ]
        }

        func memory() -> MemoryReading? {
            MemoryReading(
                totalBytes: 16 << 30, usedBytes: 8 << 30, swapTotalBytes: 0, swapUsedBytes: 0,
                breakdown: MemoryBreakdown(parts: [.init(kind: .app, bytes: Double(4 << 30))], pressure: .warning)
            )
        }

        func interfaceCounters() -> [String: InterfaceCounters] {
            ["en0": InterfaceCounters(received: UInt32(clock * 1_000), sent: 0, lastChange: 1),
             "utun3": InterfaceCounters(received: UInt32(clock * 50), sent: 0, lastChange: 1)]
        }

        func disks() -> [DiskUsage] { [] }

        func system() -> SystemReading {
            SystemReading(hostname: "example-mac.local", release: "macOS 27.0", cores: 2, uptimeSeconds: 1, load1: 1, load5: 1, load15: 1)
        }

        func processTimes() -> ProcessTimes { [7: ProcessSample(cpuTime: 0, residentBytes: 1 << 20)] }
        func processDetails(pid: Int32) -> ProcessDetails? { ProcessDetails(command: "own", user: "alice") }
        func now() -> Double { clock }
        func sleep(seconds: Double) async { clock += seconds }

        func gpus() -> [GPUReading] {
            gpuReads += 1
            return [GPUReading(name: "Apple M5 Pro", vendor: .apple, deviceUtilization: 12)]
        }

        func listAllProcesses() async -> String? {
            listings += 1
            return macProcessListing
        }

        /// pid 7 writes 4 KiB a second; pid 8 does nothing.
        func processDiskBytes() -> [Int32: DiskCounters] {
            [7: DiskCounters(read: 0, written: UInt64(clock * 4096)), 8: DiskCounters(read: 10, written: 10)]
        }
    }

    @Test func onlyADetailRoundListsTheProcessesDiskTraffic() async throws {
        let mac = CountingMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(RoundRequest(processes: false, detail: true))
        mac.clock += 2
        guard case let .reading(first) = await sampler.sample(RoundRequest(processes: false, detail: true)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(first.processIO == [ProcessIOUsage(pid: 7, command: "own", readBytesPerSecond: 0, writeBytesPerSecond: 4096)])
        // The popover alone reads none, and the next detail round starts over.
        mac.clock += 2
        guard case let .reading(popover) = await sampler.sample(RoundRequest(processes: true)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(popover.processIO.isEmpty)
        mac.clock += 2
        guard case let .reading(again) = await sampler.sample(RoundRequest(processes: true, detail: true)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(again.processIO.isEmpty)
    }

    @Test func detailRoundsListEveryProcessAtMostEveryFiveSeconds() async throws {
        let mac = CountingMac()
        let sampler = LocalHostSampler(source: mac)
        let detail = RoundRequest(processes: true, detail: true)
        _ = await sampler.sample(detail)
        #expect(mac.listings == 1)
        mac.clock += 3
        guard case let .reading(second) = await sampler.sample(detail) else {
            Issue.record("expected a reading")
            return
        }
        // 3 s later the listing is reused.
        #expect(mac.listings == 1)
        let table = try #require(second.processTable)
        #expect(table.allUsers)
        #expect(table.byCPU.map(\.command) == ["WindowServer", "Google Chrome Helper (Renderer)", "launchd"])
        #expect(table.byMemory.first?.command == "Google Chrome Helper (Renderer)")
        // The card keeps this user's own processes.
        #expect(second.topProcesses.map(\.command) == ["own"])
        mac.clock += 3
        _ = await sampler.sample(detail)
        #expect(mac.listings == 2)
        #expect(mac.gpuReads == 3)
    }

    @Test func aDetailRoundWithoutThePopoverSkipsTheOwnList() async throws {
        let mac = CountingMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(RoundRequest(processes: false, detail: true))
        mac.clock += 6
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: false, detail: true)) else {
            Issue.record("expected a reading")
            return
        }
        // ps feeds the table; the card's own list is not read.
        #expect(reading.topProcesses.isEmpty)
        #expect(reading.processTable?.allUsers == true)
        #expect(mac.listings == 2)
    }

    @Test func popoverRoundsReadTheGPUButNeverList() async throws {
        let mac = CountingMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(RoundRequest(processes: true))
        mac.clock += 3
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: true)) else {
            Issue.record("expected a reading")
            return
        }
        // The popover shows the GPU; only the detail window lists with ps.
        #expect(mac.listings == 0)
        #expect(mac.gpuReads == 2)
        #expect(!reading.gpus.isEmpty)
        // Closed rounds read no GPU.
        mac.clock += 30
        guard case let .reading(closed) = await sampler.sample(RoundRequest(processes: false)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(mac.gpuReads == 2)
        #expect(closed.gpus.isEmpty)
        let table = try #require(reading.processTable)
        #expect(!table.allUsers)
        // The card shows the busiest three; only a detail window lists the
        // processes by memory, so the popover names no more.
        #expect(!table.byCPU.isEmpty && table.byCPU.count <= LocalHostSampler.processLimit)
        #expect(table.byMemory.isEmpty)
    }

    @Test func coresBreakdownInterfacesAndMemoryPartsReachTheReading() async throws {
        let mac = CountingMac()
        let sampler = LocalHostSampler(source: mac)
        _ = await sampler.sample(RoundRequest(processes: false))
        mac.clock += 2
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: false)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(reading.coreUsage.count == 2)
        #expect(abs(reading.coreUsage[0] - 90) < 1 && abs(reading.coreUsage[1]) < 1)
        let breakdown = try #require(reading.cpuBreakdown)
        #expect(abs(breakdown.user - 30) < 1 && abs(breakdown.system - 10) < 1 && breakdown.ioWait == nil)
        #expect(reading.memoryBreakdown?.pressure == .warning)
        #expect(reading.interfaces.map(\.device) == ["en0", "utun3"])
        #expect(reading.interfaces.map(\.isPhysical) == [true, false])
        // Only the physical interface counts in the total.
        #expect(reading.receiveBytesPerSecond == 1_000)
    }

    @Test func thisMacsCoresAndPressureAreRead() throws {
        let source = LiveLocalSource()
        #expect(source.coreTicks().count == ProcessInfo.processInfo.activeProcessorCount)
        let memory = try #require(source.memory())
        #expect(memory.breakdown?.pressure != nil)
        #expect((memory.breakdown?.bytes(.app) ?? 0) > 0)
        #expect((memory.breakdown?.bytes(.wired) ?? 0) > 0)
    }

    @Test func onlyTheDetailWindowStartsPsAndAtMostEveryFiveSeconds() async throws {
        let launches = OSAllocatedUnfairLock<[String]>(initialState: [])
        let sampler = LocalHostSampler()
        try await ProcessRunner.$launchObserver.withValue({ path in launches.withLock { $0.append(path) } }) {
            _ = await sampler.sample(RoundRequest(processes: true))
            try await Task.sleep(for: .milliseconds(300))
            _ = await sampler.sample(RoundRequest(processes: true))
            #expect(launches.withLock { $0 }.isEmpty)
            // Detail rounds within five seconds of each other share one ps.
            guard let reading = await localReading(sampler, RoundRequest(processes: true, detail: true)) else {
                Issue.record("expected a reading")
                return
            }
            #expect(reading.processTable?.allUsers == true)
            #expect(!reading.gpus.isEmpty)
            _ = await sampler.sample(RoundRequest(processes: true, detail: true))
        }
        #expect(launches.withLock { $0 } == ["/bin/ps"])
    }

    @Test func psListsOtherUsersProcessesTheNativeListCannot() async throws {
        let output = try #require(await LiveLocalSource().listAllProcesses())
        let rows = ProcessListParser.parse(output)
        #expect(rows.count > 50)
        #expect(rows.contains { $0.pid == 1 && $0.user == "root" })
    }
}
