/// What the Linux agent reads through: the real files on a server
/// (`POSIXLinuxSystem`), or fixtures in the tests.
public protocol LinuxSystem: AnyObject {
    /// A small file's text; nil when it cannot be read.
    func read(_ path: String) -> String?
    /// A file's first bytes; nil when it cannot be read.
    func readBytes(_ path: String, limit: Int) -> [UInt8]?
    /// Hands a small file's bytes to `body` without copying them out; nil
    /// when it cannot be read.
    func withContents<Result>(_ path: String, _ body: (UnsafeRawBufferPointer) -> Result?) -> Result?
    /// The names in a directory; empty when it cannot be read.
    func list(_ directory: String) -> [String]
    /// statvfs of a mount point, in bytes, and the device it is on.
    func space(_ path: String) -> (size: UInt64, used: UInt64, available: UInt64, device: UInt64)?
    /// The IPv4 address of an interface and whether it is up.
    func interfaceState(_ name: String) -> (address: String?, isUp: Bool)?
    /// nvidia-smi's GPU query, when the NVIDIA driver is loaded; nil
    /// otherwise. The only program the agent may start.
    func nvidiaQuery() -> String?
    var userID: UInt32 { get }
    /// The login name of `userID`, from the session's environment.
    var userName: String? { get }
    var clockTicksPerSecond: Double { get }
    var pageSize: Double { get }
    /// Seconds on a monotonic clock.
    func monotonic() -> Double
    func sleep(seconds: Double)
}

public extension LinuxSystem {
    func withContents<Result>(_ path: String, _ body: (UnsafeRawBufferPointer) -> Result?) -> Result? {
        guard let bytes = readBytes(path, limit: 1 << 20) else { return nil }
        return bytes.withUnsafeBytes { body($0) }
    }
}

/// A Linux server read from /proc, /sys and /etc in this process: no
/// program runs for a round (nvidia-smi aside, on a host with an NVIDIA
/// driver and only for the GPU probe). CPU, network, disk and process
/// figures are differences to the previous round's counters, kept here;
/// the first round is a baseline.
public final class LinuxSampler {
    /// The busiest processes the open popover shows.
    public static let cardProcesses = 3
    /// The rows of a detail window's process tables.
    public static let detailProcesses = 15
    /// The busiest of this user's processes by disk traffic a detail window
    /// lists.
    public static let processIOLimit = 10
    /// A round that asks for processes without a recent reading of them
    /// reads them twice this many seconds apart instead of showing none.
    public static let processWarmup = 0.5
    /// Counters older than this are not differenced: a rate over a long
    /// gap says little about now.
    public static let baselineLimit = 30.0
    /// Network filesystems are left out: statvfs on a dead server blocks.
    public static let networkFilesystems: Set<String> = [
        "nfs", "nfs4", "cifs", "smb3", "smbfs", "sshfs", "fuse.sshfs", "9p", "ceph", "glusterfs", "fuse.rclone", "davfs",
    ]

    private struct Counters {
        var cpu: LinuxCPUCounters
        var cores: [LinuxCPUCounters]
        var network: [String: (received: UInt64, sent: UInt64)]
        var time: Double
    }

    private struct ProcessSample {
        var ticks: UInt64
        var start: UInt64
    }

    private let system: any LinuxSystem
    private var previous: Counters?
    private var diskBaseline: (read: UInt64, written: UInt64, time: Double)?
    private var processBaseline: (samples: [Int: ProcessSample], time: Double)?
    private var ioBaseline: (bytes: [Int: (read: UInt64, written: UInt64, start: UInt64)], time: Double)?
    private var interface: (value: AgentRound.PrimaryInterface?, time: Double)?
    private lazy var release: String = (system.read("/etc/os-release") ?? system.read("/usr/lib/os-release"))
        .flatMap(LinuxProc.parseOSRelease) ?? "Generic Linux"
    private lazy var userNames: [UInt32: String] = LinuxProc.parsePasswd(system.read("/etc/passwd") ?? "")

    public init(system: any LinuxSystem) {
        self.system = system
    }

    public func round(_ request: AgentRequest) -> AgentRound? {
        guard let stat = system.read("/proc/stat").map(LinuxProc.parseStat), let summary = stat.summary,
              let memory = system.read("/proc/meminfo").flatMap(LinuxProc.parseMeminfo)
        else {
            return nil
        }
        let network = LinuxProc.parseNetDev(system.read("/proc/net/dev") ?? "")
        let uptime = system.read("/proc/uptime").flatMap(LinuxProc.parseUptime) ?? 0
        let now = system.monotonic()
        var round = AgentRound(
            hostname: String(system.read("/proc/sys/kernel/hostname")?.trimmingSpaces ?? "localhost"),
            release: release,
            kernel: "Linux",
            uptime: uptime,
            cores: stat.cores.isEmpty ? nil : stat.cores.count,
            load: LinuxProc.parseLoadavg(system.read("/proc/loadavg") ?? ""),
            memory: Self.memory(memory),
            disks: disks()
        )

        let counters = Counters(cpu: summary, cores: stat.cores, network: network, time: now)
        let last = previous
        previous = counters
        if let last, counters.time > last.time, let shares = summary.shares(since: last.cpu) {
            let elapsed = counters.time - last.time
            round.cpu = shares.busy
            round.cpuParts = .init(user: shares.user, system: shares.system, ioWait: shares.ioWait, nice: shares.nice)
            if stat.cores.count == last.cores.count {
                round.coreUse = zip(stat.cores, last.cores).map { $0.shares(since: $1)?.busy ?? 0 }
            }
            round.interfaces = network.compactMap { device, now -> AgentRound.Interface? in
                guard let then = last.network[device], now.received >= then.received, now.sent >= then.sent else { return nil }
                return .init(
                    device: device,
                    receive: Int((Double(now.received - then.received) / elapsed).rounded()),
                    transmit: Int((Double(now.sent - then.sent) / elapsed).rounded())
                )
            }
            .sorted { $0.device < $1.device }
        } else {
            round.baseline = true
        }

        let probes = request.probes
        if probes.contains(.disk) {
            round.diskIO = diskRates(now: now)
        } else {
            diskBaseline = nil
        }
        if probes.contains(.processes) || probes.contains(.processIO) {
            let scan = scanProcesses()
            if probes.contains(.processes) {
                round.processes = processes(scan: scan, request: request, memoryTotal: memory.total, uptime: uptime, baselineRound: round.baseline)
            } else {
                processBaseline = nil
            }
            if probes.contains(.processIO) {
                round.processIO = processIO(scan: scan, now: system.monotonic())
            } else {
                ioBaseline = nil
            }
        } else {
            processBaseline = nil
            ioBaseline = nil
        }
        if probes.contains(.sensors) {
            round.sensors = sensors()
        }
        if probes.contains(.gpu), let output = system.nvidiaQuery() {
            round.gpus = LinuxProc.parseNvidiaSMI(output)
        }
        if !probes.isEmpty {
            round.primaryInterface = primaryInterface(now: now)
        }
        return round
    }

    private static func memory(_ memory: LinuxMemory) -> AgentRound.Memory {
        var parts: [AgentRound.Memory.Part] = [
            .init(kind: "used", bytes: memory.used),
            .init(kind: "buffers", bytes: memory.buffers),
            .init(kind: "cached", bytes: memory.cached),
        ]
        if let available = memory.available {
            parts.append(.init(kind: "available", bytes: available))
        }
        parts.append(.init(kind: "free", bytes: memory.free))
        return AgentRound.Memory(
            used: memory.used,
            total: memory.total,
            swapUsed: max(0, memory.swapTotal - memory.swapFree),
            swapTotal: memory.swapTotal,
            parts: parts
        )
    }

    /// Every mounted filesystem with blocks, once per device, as df lists
    /// them; FleetBar's filter picks the disks it shows.
    private func disks() -> [AgentRound.Disk] {
        var seen: Set<UInt64> = []
        var disks: [AgentRound.Disk] = []
        for mount in LinuxProc.parseMounts(system.read("/proc/self/mounts") ?? "") {
            guard !LinuxProc.pseudoFilesystems.contains(mount.type), !Self.networkFilesystems.contains(mount.type),
                  let space = system.space(mount.mountPoint), space.size > 0, seen.insert(space.device).inserted
            else {
                continue
            }
            disks.append(.init(mount: mount.mountPoint, size: Double(space.size), used: Double(space.used), free: Double(space.available)))
        }
        return disks
    }

    private func diskRates(now: Double) -> AgentRound.DiskRates? {
        guard let counters = system.read("/proc/diskstats").flatMap(LinuxProc.parseDiskstats) else {
            diskBaseline = nil
            return nil
        }
        defer { diskBaseline = (counters.read, counters.written, now) }
        guard let baseline = diskBaseline else { return nil }
        let elapsed = now - baseline.time
        guard elapsed > 0, elapsed <= Self.baselineLimit else { return nil }
        let read = counters.read >= baseline.read ? Double(counters.read - baseline.read) : 0
        let written = counters.written >= baseline.written ? Double(counters.written - baseline.written) : 0
        return .init(read: read / elapsed, write: written / elapsed, totalRead: Double(counters.read), totalWritten: Double(counters.written))
    }

    // MARK: - Processes

    private func scanProcesses() -> [Int: LinuxProcessStat] {
        var processes: [Int: LinuxProcessStat] = [:]
        for name in system.list("/proc") where name.first?.isNumber == true && name.allSatisfy(\.isNumber) {
            if let stat = system.withContents("/proc/\(name)/stat", LinuxProc.parseProcessStat) {
                processes[stat.pid] = stat
            }
        }
        return processes
    }

    private func processes(scan: [Int: LinuxProcessStat], request: AgentRequest, memoryTotal: Double, uptime: Double, baselineRound: Bool) -> AgentRound.Processes? {
        var scan = scan
        var now = system.monotonic()
        if let baseline = processBaseline, now - baseline.time > Self.baselineLimit {
            processBaseline = nil
        }
        if processBaseline == nil {
            processBaseline = (scan.mapValues { ProcessSample(ticks: $0.cpuTicks, start: $0.startTicks) }, now)
            // The first round of a session is a baseline anyway; a later one
            // waits a moment rather than show no processes.
            if baselineRound { return nil }
            system.sleep(seconds: Self.processWarmup)
            scan = scanProcesses()
            now = system.monotonic()
        }
        guard let baseline = processBaseline else { return nil }
        processBaseline = (scan.mapValues { ProcessSample(ticks: $0.cpuTicks, start: $0.startTicks) }, now)
        let elapsed = now - baseline.time
        guard elapsed > 0 else { return nil }

        let ticksPerSecond = system.clockTicksPerSecond
        let shares: [(pid: Int, cpu: Double)] = scan.values.map { process in
            let then = baseline.samples[process.pid].flatMap { $0.start == process.startTicks && $0.ticks <= process.cpuTicks ? $0.ticks : nil } ?? 0
            return (process.pid, Double(process.cpuTicks - then) / ticksPerSecond / elapsed * 100)
        }
        let limit = request.detail ? Self.detailProcesses : Self.cardProcesses
        let busiest = shares.sorted { $0.cpu != $1.cpu ? $0.cpu > $1.cpu : $0.pid < $1.pid }.prefix(limit)
        let cpuByPID = Dictionary(uniqueKeysWithValues: shares.map { ($0.pid, $0.cpu) })
        func describe(_ pid: Int) -> AgentRound.Process? {
            guard let process = scan[pid] else { return nil }
            let resident = Double(process.residentPages) * system.pageSize
            let uid = system.read("/proc/\(pid)/status").flatMap(LinuxProc.parseEffectiveUID)
            let args = commandLine(pid)
            return AgentRound.Process(
                pid: pid,
                name: ProcessNames.display(commandLine: args, comm: process.comm),
                args: args,
                user: uid.map(userName) ?? "?",
                cpu: cpuByPID[pid] ?? 0,
                resident: resident,
                memoryPercent: memoryTotal > 0 ? resident / memoryTotal * 100 : nil,
                elapsed: max(0, uptime - Double(process.startTicks) / ticksPerSecond)
            )
        }
        let byCPU = busiest.compactMap { describe($0.pid) }
        var byMemory: [AgentRound.Process] = []
        if request.detail {
            let largest = scan.values.sorted { ($0.residentPages, -$0.pid) > ($1.residentPages, -$1.pid) }.prefix(limit)
            let described = Dictionary(uniqueKeysWithValues: byCPU.map { ($0.pid, $0) })
            byMemory = largest.compactMap { described[$0.pid] ?? describe($0.pid) }
        }
        return AgentRound.Processes(byCPU: byCPU, byMemory: byMemory, allUsers: true)
    }

    private func userName(_ uid: UInt32) -> String {
        if let name = userNames[uid] { return name }
        if uid == system.userID, let name = system.userName { return name }
        return String(uid)
    }

    /// The disk traffic of this user's own processes: /proc/<pid>/io reads
    /// only for them (without root), so the others' fail and are skipped.
    private func processIO(scan: [Int: LinuxProcessStat], now: Double) -> [AgentRound.ProcessIO] {
        var bytes: [Int: (read: UInt64, written: UInt64, start: UInt64)] = [:]
        for process in scan.values {
            if let io = system.read("/proc/\(process.pid)/io").flatMap(LinuxProc.parseProcessIO) {
                bytes[process.pid] = (io.read, io.written, process.startTicks)
            }
        }
        defer { ioBaseline = (bytes, now) }
        guard let baseline = ioBaseline else { return [] }
        let elapsed = now - baseline.time
        guard elapsed > 0, elapsed <= Self.baselineLimit else { return [] }
        let rates: [AgentRound.ProcessIO] = bytes.compactMap { pid, now in
            guard let then = baseline.bytes[pid], then.start == now.start, now.read >= then.read, now.written >= then.written else { return nil }
            let read = Double(now.read - then.read) / elapsed
            let write = Double(now.written - then.written) / elapsed
            guard read + write > 0 else { return nil }
            return .init(pid: pid, name: scan[pid]?.comm ?? "?", read: read, write: write)
        }
        return rates.sorted { ($0.read + $0.write, -$0.pid) > ($1.read + $1.write, -$1.pid) }
            .prefix(Self.processIOLimit)
            .map { usage in
                var usage = usage
                usage.name = ProcessNames.display(commandLine: commandLine(usage.pid), comm: usage.name)
                return usage
            }
    }

    private func commandLine(_ pid: Int) -> String? {
        system.readBytes("/proc/\(pid)/cmdline", limit: 4096).flatMap { LinuxProc.parseCommandLine($0) }
    }

    // MARK: - Sensors and the network

    /// Every hwmon temperature that reads, by chip and label.
    private func sensors() -> [AgentRound.Sensor] {
        var sensors: [AgentRound.Sensor] = []
        for chip in system.list("/sys/class/hwmon").sorted(by: Self.naturalOrder) where chip.hasPrefix("hwmon") {
            let directory = "/sys/class/hwmon/\(chip)"
            let name = system.read("\(directory)/name").map { String($0.trimmingSpaces) } ?? chip
            let inputs = system.list(directory).filter { $0.hasPrefix("temp") && $0.hasSuffix("_input") }.sorted(by: Self.naturalOrder)
            for input in inputs {
                guard let celsius = system.read("\(directory)/\(input)").flatMap(LinuxProc.parseMillidegrees) else { continue }
                let stem = input.dropLast("_input".count)
                let label = system.read("\(directory)/\(stem)_label").map { String($0.trimmingSpaces) } ?? String(stem)
                sensors.append(.init(chip: name, label: label.isEmpty ? String(stem) : label, celsius: celsius))
            }
        }
        return sensors
    }

    /// temp2 before temp10.
    static func naturalOrder(_ lhs: String, _ rhs: String) -> Bool {
        let left = (lhs.filter { !$0.isNumber }, Int(lhs.filter(\.isNumber)) ?? 0)
        let right = (rhs.filter { !$0.isNumber }, Int(rhs.filter(\.isNumber)) ?? 0)
        return left.0 != right.0 ? left.0 < right.0 : left.1 < right.1
    }

    /// The interface of the default route and its address, read again
    /// after a minute.
    private func primaryInterface(now: Double) -> AgentRound.PrimaryInterface? {
        if let interface, now - interface.time < 60 { return interface.value }
        var value: AgentRound.PrimaryInterface?
        if let name = system.read("/proc/net/route").flatMap(LinuxProc.parseDefaultRoute) {
            let state = system.interfaceState(name)
            value = .init(name: name, isUp: state?.isUp ?? false, address: state?.address)
        }
        interface = (value, now)
        return value
    }
}
