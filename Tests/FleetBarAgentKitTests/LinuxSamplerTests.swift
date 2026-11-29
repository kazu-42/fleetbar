@testable import FleetBarAgentKit
import Testing

/// Text in the formats of a Linux 6.x server's files, made up.
enum Fixtures {
    static func stat(user: UInt64, system: UInt64, idle: UInt64, ioWait: UInt64 = 0) -> String {
        """
        cpu  \(user) 0 \(system) \(idle) \(ioWait) 0 10 0 0 0
        cpu0 \(user / 2) 0 \(system / 2) \(idle / 2) \(ioWait / 2) 0 5 0 0 0
        cpu1 \(user / 2) 0 \(system / 2) \(idle / 2) \(ioWait / 2) 0 5 0 0 0
        intr 1234 0 0
        ctxt 99
        btime 1700000000
        procs_running 1
        """
    }

    static let meminfo = """
    MemTotal:        8000000 kB
    MemFree:         1000000 kB
    MemAvailable:    6000000 kB
    Buffers:          500000 kB
    Cached:          3000000 kB
    SwapCached:            0 kB
    SwapTotal:       2000000 kB
    SwapFree:        1500000 kB
    SReclaimable:     250000 kB
    HugePages_Total:       0
    """

    static func netDev(received: UInt64, sent: UInt64) -> String {
        """
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo: 9000 10    0    0    0     0          0         0 9000 10    0    0    0     0       0          0
          ens4: \(received) 2854629    0    0    0     0          0         0 \(sent) 2668320    0    0    0     0       0          0
        docker0: 500 7    0    0    0     0          0         0 900 8    0    0    0     0       0          0
        """
    }

    static func diskstats(readSectors: UInt64, writtenSectors: UInt64) -> String {
        """
         259       0 nvme0n1 456746 49219 \(readSectors) 602002 8409305 9823098 \(writtenSectors) 133660665 0 30846922 166983247
         259       1 nvme0n1p1 456124 47685 19099023 601450 8409280 9823073 463806840 133660640 0 33154911 166982671
           7       0 loop0 100 0 2000 0 0 0 0 0 0 10 10
         253       0 dm-0 100 0 5000 0 0 0 7000 0 0 10 10
        """
    }

    static let mounts = """
    /dev/root / ext4 rw,relatime,discard 0 0
    devtmpfs /dev devtmpfs rw,nosuid 0 0
    proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0
    sysfs /sys sysfs rw,nosuid,nodev,noexec,relatime 0 0
    tmpfs /dev/shm tmpfs rw,nosuid,nodev 0 0
    tmpfs /run tmpfs rw,nosuid,nodev,size=1024k 0 0
    /dev/loop0 /snap/core24/2307 squashfs ro,nodev,relatime 0 0
    /dev/sdb1 /mnt/backup\\040disk ext4 rw,relatime 0 0
    /dev/root /var/lib/docker/overlay ext4 rw,relatime 0 0
    files:/export /mnt/nfs nfs4 rw,relatime 0 0
    """

    static let osRelease = """
    NAME="Ubuntu"
    VERSION="24.04.5 LTS (Noble Numbat)"
    PRETTY_NAME="Ubuntu 24.04.5 LTS"
    ID=ubuntu
    """

    static let passwd = """
    root:x:0:0:root:/root:/bin/bash
    daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
    # a comment
    deploy:x:1000:1000:Deploy:/home/deploy:/bin/bash
    """

    static let route = """
    Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT
    ens4\t0100500A\t00000000\t0001\t0\t0\t100\tFFFFFFFF\t0\t0\t0
    ens4\t00000000\t0100500A\t0003\t0\t0\t100\t00000000\t0\t0\t0
    wg0\t00000000\t00000000\t0001\t0\t0\t50\t00000000\t0\t0\t0
    """

    /// One process's stat line: its name, CPU ticks, start and resident
    /// pages in the fields the kernel puts them.
    static func processStat(pid: Int, comm: String, ticks: UInt64, start: UInt64, pages: UInt64) -> String {
        let utime = ticks / 2
        let stime = ticks - utime
        return "\(pid) (\(comm)) S 1 \(pid) \(pid) 0 -1 4194304 684 2226 0 0 \(utime) \(stime) 0 0 20 0 1 0 \(start) 6418432 \(pages) 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 4 0 0 0 0 0\n"
    }

    static func status(uid: UInt32) -> String {
        "Name:\tx\nUmask:\t0022\nState:\tS (sleeping)\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nGid:\t0\t0\t0\t0\n"
    }

    static func io(read: UInt64, written: UInt64) -> String {
        "rchar: 7088\nwchar: 0\nsyscr: 10\nsyscw: 0\nread_bytes: \(read)\nwrite_bytes: \(written)\ncancelled_write_bytes: 0\n"
    }
}

@Suite struct LinuxProcTests {
    @Test func statReadsTheSummaryAndEachCPU() throws {
        let stat = LinuxProc.parseStat(Fixtures.stat(user: 100, system: 50, idle: 850))
        let summary = try #require(stat.summary)
        #expect(summary.user == 100 && summary.system == 50 && summary.idle == 850 && summary.softIRQ == 10)
        #expect(stat.cores.count == 2)
        let later = LinuxProc.parseStat(Fixtures.stat(user: 200, system: 100, idle: 1650, ioWait: 50)).summary!
        let shares = try #require(later.shares(since: summary))
        // 100 user, 50 system, 50 iowait of 1000 ticks; iowait counts as busy, as MachineStatus counts it.
        #expect(abs(shares.busy - 20) < 1e-9)
        #expect(abs(shares.user - 10) < 1e-9 && abs(shares.ioWait - 5) < 1e-9)
        #expect(summary.shares(since: later) == nil)
    }

    @Test func meminfoIsInBytesWithReclaimableCache() throws {
        let memory = try #require(LinuxProc.parseMeminfo(Fixtures.meminfo))
        #expect(memory.total == 8_000_000 * 1024)
        #expect(memory.available == Double(6_000_000 * 1024))
        #expect(memory.cached == 3_250_000 * 1024)
        #expect(memory.used == 2_000_000 * 1024)
        #expect(memory.swapTotal - memory.swapFree == 500_000 * 1024)
        var old = memory
        old.available = nil
        #expect(old.used == (8_000_000 - 1_000_000 - 3_250_000 - 500_000) * 1024)
        #expect(LinuxProc.parseMeminfo("MemFree: 10 kB") == nil)
    }

    @Test func netDevListsEachInterfaceOnce() {
        let devices = LinuxProc.parseNetDev(Fixtures.netDev(received: 3_693_391_790, sent: 2_401_330_730))
        #expect(devices.count == 3)
        #expect(devices["ens4"]?.received == 3_693_391_790)
        #expect(devices["ens4"]?.sent == 2_401_330_730)
        let twice = LinuxProc.parseNetDev(Fixtures.netDev(received: 1, sent: 2) + "\n  ens4: 1 0 0 0 0 0 0 0 2 0 0 0 0 0 0 0")
        #expect(twice["ens4"] == nil)
    }

    @Test func diskstatsCountsWholeDisksOnly() throws {
        let counters = try #require(LinuxProc.parseDiskstats(Fixtures.diskstats(readSectors: 1000, writtenSectors: 3000)))
        #expect(counters.read == 1000 * 512)
        #expect(counters.written == 3000 * 512)
        for name in ["sda", "vdb", "xvda", "nvme0n1", "mmcblk0"] { #expect(LinuxProc.isWholeDisk(Substring(name))) }
        for name in ["sda1", "nvme0n1p2", "mmcblk0p1", "loop0", "dm-0", "md127", "sr0", "zram0"] { #expect(!LinuxProc.isWholeDisk(Substring(name))) }
    }

    @Test func aProcessNameMayHoldSpacesAndParentheses() throws {
        let line = Fixtures.processStat(pid: 4242, comm: "tmux: server) (x", ticks: 301, start: 13_234_378, pages: 433)
        let stat = try #require(LinuxProc.parseProcessStat(line))
        #expect(stat.pid == 4242)
        #expect(stat.comm == "tmux: server) (x")
        #expect(stat.cpuTicks == 301)
        #expect(stat.startTicks == 13_234_378)
        #expect(stat.residentPages == 433)
        #expect(LinuxProc.parseProcessStat("4242 (cut") == nil)
        #expect(LinuxProc.parseProcessStat("x1 (a) S 1 2 3") == nil)
        #expect(LinuxProc.parseProcessStat("1 (a) S 1 2 3") == nil)
    }

    @Test func statusIOAndCommandLines() throws {
        #expect(LinuxProc.parseEffectiveUID(status: Fixtures.status(uid: 1000)) == 1000)
        let io = try #require(LinuxProc.parseProcessIO(Fixtures.io(read: 4096, written: 8192)))
        #expect(io.read == 4096 && io.written == 8192)
        #expect(LinuxProc.parseProcessIO("rchar: 1\n") == nil)
        let bytes = Array("/usr/bin/python3\0-m\0http.server\0".utf8)
        #expect(LinuxProc.parseCommandLine(bytes) == "/usr/bin/python3 -m http.server")
        #expect(LinuxProc.parseCommandLine([]) == nil)
        #expect(LinuxProc.parseCommandLine(Array("a\u{1}b".utf8)) == "a b")
    }

    @Test func mountsUnescapeTheirNames() {
        let mounts = LinuxProc.parseMounts(Fixtures.mounts)
        #expect(mounts.count == 10)
        #expect(mounts[7].mountPoint == "/mnt/backup disk")
        #expect(mounts[9].type == "nfs4")
    }

    @Test func releaseUsersRouteLoadAndSensors() {
        #expect(LinuxProc.parseOSRelease(Fixtures.osRelease) == "Ubuntu 24.04.5 LTS")
        #expect(LinuxProc.parseOSRelease("NAME='Alpine Linux'\nID=alpine") == "Alpine Linux")
        let users = LinuxProc.parsePasswd(Fixtures.passwd)
        #expect(users == [0: "root", 1: "daemon", 1000: "deploy"])
        #expect(LinuxProc.parseDefaultRoute(Fixtures.route) == "wg0")
        #expect(LinuxProc.parseDefaultRoute(Fixtures.route.replacingOccurrences(of: "wg0\t00000000\t00000000\t0001", with: "wg0\t00000000\t00000000\t0000")) == "ens4")
        #expect(LinuxProc.parseLoadavg("0.02 0.04 0.10 1/718 660093\n") == [0.02, 0.04, 0.10])
        #expect(LinuxProc.parseUptime("132343.79 1751507.99\n") == 132_343.79)
        #expect(LinuxProc.parseMillidegrees("29850\n") == 29.85)
        #expect(LinuxProc.parseMillidegrees("-300000") == nil)
        #expect(LinuxProc.parseNvidiaSMI("NVIDIA L4, 37, 1024, 23034\n").first == AgentRound.GPU(
            name: "NVIDIA L4", vendor: "nvidia", utilization: 37, memoryUsed: 1024 * 1_048_576, memoryLimit: 23034 * 1_048_576
        ))
    }
}

/// A server's files in memory, changed between rounds by the test.
final class FakeLinux: LinuxSystem {
    var files: [String: String] = [:]
    var spaces: [String: (size: UInt64, used: UInt64, available: UInt64, device: UInt64)] = [:]
    var clock = 100.0
    var slept: [Double] = []
    var nvidia: String?
    let userID: UInt32 = 1000
    let userName: String? = "deploy"
    let clockTicksPerSecond = 100.0
    let pageSize = 4096.0

    func read(_ path: String) -> String? { files[path] }
    func readBytes(_ path: String, limit: Int) -> [UInt8]? { files[path].map { Array($0.utf8.prefix(limit)) } }

    func list(_ directory: String) -> [String] {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        var names = Set<String>()
        for path in files.keys where path.hasPrefix(prefix) {
            if let name = path.dropFirst(prefix.count).split(separator: "/").first { names.insert(String(name)) }
        }
        return names.sorted()
    }

    func space(_ path: String) -> (size: UInt64, used: UInt64, available: UInt64, device: UInt64)? { spaces[path] }
    func interfaceState(_ name: String) -> (address: String?, isUp: Bool)? { name == "wg0" ? ("10.9.0.2", true) : nil }
    func nvidiaQuery() -> String? { nvidia }
    func monotonic() -> Double { clock }
    func sleep(seconds: Double) {
        slept.append(seconds)
        clock += seconds
    }

    /// The counters of a round; every number grows with `step`.
    func set(step: UInt64) {
        files["/proc/stat"] = Fixtures.stat(user: 1000 + 100 * step, system: 500 + 50 * step, idle: 10000 + 850 * step)
        files["/proc/meminfo"] = Fixtures.meminfo
        files["/proc/net/dev"] = Fixtures.netDev(received: 1_000_000 + 30_000 * step, sent: 2_000_000 + 3000 * step)
        files["/proc/diskstats"] = Fixtures.diskstats(readSectors: 1000 + 60 * step, writtenSectors: 5000 + 120 * step)
        files["/proc/uptime"] = "\(5000 + 3 * step).00 9999.00\n"
        files["/proc/loadavg"] = "0.50 0.40 0.30 1/200 4000\n"
        files["/proc/sys/kernel/hostname"] = "build-01\n"
        files["/etc/os-release"] = Fixtures.osRelease
        files["/etc/passwd"] = Fixtures.passwd
        files["/proc/self/mounts"] = Fixtures.mounts
        files["/proc/net/route"] = Fixtures.route
        files["/sys/class/hwmon/hwmon0/name"] = "nvme\n"
        files["/sys/class/hwmon/hwmon0/temp1_input"] = "41850\n"
        files["/sys/class/hwmon/hwmon0/temp1_label"] = "Composite\n"
        files["/sys/class/hwmon/hwmon0/temp2_input"] = "39000\n"
        files["/sys/class/hwmon/hwmon1/name"] = "k10temp\n"
        files["/sys/class/hwmon/hwmon1/temp1_input"] = "55125\n"
        // pid 1: root's init; 300: this user's busy node; 301: another user's.
        files["/proc/1/stat"] = Fixtures.processStat(pid: 1, comm: "systemd", ticks: 500 + step, start: 1, pages: 3000)
        files["/proc/1/status"] = Fixtures.status(uid: 0)
        files["/proc/1/cmdline"] = "/sbin/init\0splash\0"
        files["/proc/300/stat"] = Fixtures.processStat(pid: 300, comm: "MainThread", ticks: 9000 + 150 * step, start: 400_000, pages: 50000)
        files["/proc/300/status"] = Fixtures.status(uid: 1000)
        files["/proc/300/cmdline"] = "/usr/bin/node\0/srv/app/server.js\0"
        files["/proc/300/io"] = Fixtures.io(read: 4096 * step, written: 40960 * step)
        files["/proc/301/stat"] = Fixtures.processStat(pid: 301, comm: "postgres", ticks: 2000 + 30 * step, start: 300_000, pages: 90000)
        files["/proc/301/status"] = Fixtures.status(uid: 2000)
        files["/proc/301/cmdline"] = "postgres: writer\0"
        files["/proc/self"] = nil
    }
}

@Suite struct LinuxSamplerTests {
    private func server() -> FakeLinux {
        let linux = FakeLinux()
        linux.spaces = [
            "/": (100_000, 40000, 55000, 1),
            "/dev/shm": (5000, 0, 5000, 20),
            "/run": (1000, 10, 990, 21),
            "/mnt/backup disk": (900_000, 1000, 899_000, 3),
            "/var/lib/docker/overlay": (100_000, 40000, 55000, 1),
            "/mnt/nfs": (1, 1, 1, 9),
        ]
        linux.set(step: 0)
        return linux
    }

    @Test func theFirstRoundIsABaselineThenRatesFollow() throws {
        let linux = server()
        let sampler = LinuxSampler(system: linux)
        let first = try #require(sampler.round(AgentRequest(id: 1, detail: false, probes: [])))
        #expect(first.baseline)
        #expect(first.cpu == nil)
        #expect(first.hostname == "build-01")
        #expect(first.release == "Ubuntu 24.04.5 LTS")
        #expect(first.cores == 2)
        #expect(first.load == [0.5, 0.4, 0.3])
        #expect(first.memory.used == 2_000_000 * 1024)
        #expect(first.memory.parts.map(\.kind) == ["used", "buffers", "cached", "available", "free"])

        linux.clock += 3
        linux.set(step: 1)
        let second = try #require(sampler.round(AgentRequest(id: 2, detail: false, probes: [])))
        #expect(!second.baseline)
        // 100 user + 50 system of 1000 ticks.
        #expect(abs((second.cpu ?? 0) - 15) < 1e-9)
        #expect(second.coreUse.count == 2)
        let ens4 = try #require(second.interfaces.first { $0.device == "ens4" })
        #expect(ens4.receive == 10000 && ens4.transmit == 1000)
        // A closed round reads no processes, disks' rates, sensors or GPUs.
        #expect(second.processes == nil && second.diskIO == nil && second.sensors.isEmpty && second.primaryInterface == nil)
    }

    @Test func disksAreTheRealFilesystemsOncePerDevice() throws {
        let round = try #require(LinuxSampler(system: server()).round(AgentRequest(id: 1, detail: false, probes: [])))
        // Pseudo filesystems, snaps and network mounts are left out, a bind
        // of the root's device too; FleetBar's filter hides /dev and /run.
        #expect(round.disks.map(\.mount) == ["/", "/dev/shm", "/run", "/mnt/backup disk"])
        #expect(round.disks[0] == AgentRound.Disk(mount: "/", size: 100_000, used: 40000, free: 55000))
    }

    @Test func processesAreTheBusiestSinceTheLastRound() throws {
        let linux = server()
        let sampler = LinuxSampler(system: linux)
        let request = AgentRequest(id: 1, detail: false, probes: [.processes, .disk])
        // The baseline round records the processes' times, nothing more.
        let first = try #require(sampler.round(request))
        #expect(first.processes == nil)
        #expect(linux.slept.isEmpty)
        linux.clock += 3
        linux.set(step: 1)
        let second = try #require(sampler.round(request))
        let processes = try #require(second.processes)
        #expect(processes.allUsers)
        #expect(processes.byMemory.isEmpty)
        #expect(processes.byCPU.map(\.pid) == [300, 301, 1])
        let node = processes.byCPU[0]
        // 150 ticks at 100 a second over 3 seconds: half a core.
        #expect(abs(node.cpu - 50) < 1e-9)
        // Named from the command line, not the thread's name.
        #expect(node.name == "node")
        #expect(node.args == "/usr/bin/node /srv/app/server.js")
        #expect(node.user == "deploy")
        #expect(node.resident == Double(50000 * 4096))
        #expect(processes.byCPU[1].user == "2000")
        #expect(processes.byCPU[2].user == "root")
        #expect(second.diskIO == AgentRound.DiskRates(read: 60 * 512 / 3, write: 120 * 512 / 3, totalRead: 1060 * 512, totalWritten: 5120 * 512))
        #expect(second.primaryInterface == AgentRound.PrimaryInterface(name: "wg0", isUp: true, address: "10.9.0.2"))
    }

    @Test func aLateFirstAskForProcessesWaitsAMomentInsteadOfShowingNone() throws {
        let linux = server()
        let sampler = LinuxSampler(system: linux)
        _ = sampler.round(AgentRequest(id: 1, detail: false, probes: []))
        linux.clock += 30
        linux.set(step: 10)
        let round = try #require(sampler.round(AgentRequest(id: 2, detail: false, probes: [.processes])))
        #expect(linux.slept == [LinuxSampler.processWarmup])
        #expect(round.processes?.byCPU.count == 3)
    }

    @Test func aDetailRoundAddsMemoryOrderSensorsAndOwnProcessesIO() throws {
        let linux = server()
        let sampler = LinuxSampler(system: linux)
        let request = AgentRequest(id: 1, detail: true, probes: [.processes, .disk, .sensors, .processIO, .gpu])
        _ = sampler.round(request)
        linux.clock += 2
        linux.set(step: 1)
        let round = try #require(sampler.round(request))
        #expect(round.processes?.byMemory.map(\.pid) == [301, 300, 1])
        #expect(round.sensors == [
            .init(chip: "nvme", label: "Composite", celsius: 41.85),
            .init(chip: "nvme", label: "temp2", celsius: 39),
            .init(chip: "k10temp", label: "temp1", celsius: 55.125),
        ])
        // Only this user's process has readable I/O counters.
        #expect(round.processIO == [.init(pid: 300, name: "node", read: 2048, write: 20480)])
        // No NVIDIA driver: no GPU, and nvidia-smi never runs.
        #expect(round.gpus.isEmpty)
        linux.nvidia = "NVIDIA L4, 5, 100, 200\n"
        linux.clock += 2
        #expect(sampler.round(request)?.gpus.first?.name == "NVIDIA L4")
    }

    @Test func aServerWithoutStatisticsGivesNoRound() {
        let linux = FakeLinux()
        #expect(LinuxSampler(system: linux).round(AgentRequest(id: 1, detail: false, probes: [])) == nil)
    }
}
