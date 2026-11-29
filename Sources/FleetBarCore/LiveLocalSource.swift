import Darwin
import Foundation

/// Where `LocalHostSampler` reads this Mac. `LiveLocalSource` asks the
/// kernel; tests substitute readings of their own.
public protocol LocalSource: AnyObject {
    func cpuTicks() -> CPUTicks?
    func memory() -> MemoryReading?
    func interfaceCounters() -> [String: InterfaceCounters]
    /// Every mount that could be a disk, before `DiskFilter.shown`.
    func disks() -> [DiskUsage]
    func system() -> SystemReading
    func processTimes() -> ProcessTimes
    /// nil once the process has exited.
    func processDetails(pid: Int32) -> ProcessDetails?
    /// Seconds on a monotonic clock that stops while the Mac sleeps, the
    /// clock rates are taken over.
    func now() -> Double
    func sleep(seconds: Double) async
    /// The tick counters of each logical CPU.
    func coreTicks() -> [CPUTicks]
    func gpus() -> [GPUReading]
    /// The CPU's performance levels, fastest first; empty without them.
    func coreLevels() -> [CoreLevel]
    /// The bytes every disk has read and written since boot.
    func diskCounters() -> DiskCounters?
    /// The internal battery; nil without one.
    func battery() -> BatteryReading?
    /// The interface the Mac reaches the network through.
    func primaryInterface() -> PrimaryInterface?
    /// `ps` output listing every user's processes, or nil when it could not
    /// run. The only process This Mac's sampler ever starts, and only for
    /// an open detail window.
    func listAllProcesses() async -> String?
    /// The bytes each of this user's processes has made the disks read and
    /// write since it started.
    func processDiskBytes() -> [Int32: DiskCounters]
}

public extension LocalSource {
    func coreTicks() -> [CPUTicks] { [] }
    func gpus() -> [GPUReading] { [] }
    func coreLevels() -> [CoreLevel] { [] }
    func diskCounters() -> DiskCounters? { nil }
    func battery() -> BatteryReading? { nil }
    func primaryInterface() -> PrimaryInterface? { nil }
    func listAllProcesses() async -> String? { nil }
    func processDiskBytes() -> [Int32: DiskCounters] { [:] }
}

/// This Mac's kernel through Mach host statistics, sysctl, getifaddrs,
/// getfsstat/statfs and libproc. Every call returns at once and none
/// starts a process. Owned by one sampler and called serially.
public final class LiveLocalSource: LocalSource {
    /// mach_host_self() hands out a new send right on every call; one is
    /// kept for the process instead.
    private static let host = mach_host_self()
    /// The page size host_statistics64 counts in, as vm_stat reads it;
    /// 16 KiB on Apple silicon. 0 fails the memory reading.
    private static let pageSize: UInt64 = {
        var size: vm_size_t = 0
        return host_page_size(host, &size) == KERN_SUCCESS ? UInt64(size) : 0
    }()

    private static let memorySize: UInt64 = {
        var size: UInt64 = 0
        return sysctlValue("hw.memsize", &size) ? size : 0
    }()

    private static let logicalCPUs: Int? = {
        var count: Int32 = 0
        return sysctlValue("hw.logicalcpu", &count) && count > 0 ? Int(count) : nil
    }()

    /// sw_vers prints "27.0" and "27.0.1": the patch only when there is one.
    private static let release: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var number = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion != 0 { number += ".\(version.patchVersion)" }
        return "macOS \(number)"
    }()

    private var userNames: [uid_t: String] = [:]

    public init() {}

    public func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(Self.host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        // Indexed by CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE, CPU_STATE_NICE.
        let ticks = info.cpu_ticks
        return CPUTicks(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
    }

    public func memory() -> MemoryReading? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(Self.host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, Self.memorySize > 0, Self.pageSize > 0 else { return nil }
        let used = MemoryReading.usedBytes(
            pageSize: Self.pageSize,
            internalPages: UInt64(stats.internal_page_count),
            purgeablePages: UInt64(stats.purgeable_count),
            wiredPages: UInt64(stats.wire_count),
            compressorPages: UInt64(stats.compressor_page_count),
            // Left 0 by a kernel that predates the field.
            tagStoragePages: stats.total_tag_storage_pages
        )
        // A Mac without swap reports zeros.
        var swap = xsw_usage()
        let hasSwap = Self.sysctlValue("vm.swapusage", &swap)
        return MemoryReading(
            totalBytes: Self.memorySize,
            usedBytes: min(used, Self.memorySize),
            swapTotalBytes: hasSwap ? swap.xsu_total : 0,
            swapUsedBytes: hasSwap ? swap.xsu_used : 0,
            breakdown: Self.breakdown(stats)
        )
    }

    /// Activity Monitor's parts: App Memory, Wired, Compressed (and the tag
    /// storage of a Mac with memory tagging), Cached Files (file-backed and
    /// purgeable pages), free pages as vm_stat counts them, and the
    /// pressure level.
    private static func breakdown(_ stats: vm_statistics64_data_t) -> MemoryBreakdown {
        let page = Double(pageSize)
        let internalPages = Double(stats.internal_page_count)
        let purgeable = Double(stats.purgeable_count)
        var parts: [MemoryBreakdown.Part] = [
            .init(kind: .app, bytes: max(0, internalPages - purgeable) * page),
            .init(kind: .wired, bytes: Double(stats.wire_count) * page),
            .init(kind: .compressed, bytes: Double(stats.compressor_page_count) * page),
        ]
        if stats.total_tag_storage_pages > 0 {
            parts.append(.init(kind: .tagStorage, bytes: Double(stats.total_tag_storage_pages) * page))
        }
        parts.append(.init(kind: .cached, bytes: (Double(stats.external_page_count) + purgeable) * page))
        parts.append(.init(kind: .free, bytes: max(0, Double(stats.free_count) - Double(stats.speculative_count)) * page))
        var level: Int32 = 0
        let pressure = sysctlValue("kern.memorystatus_vm_pressure_level", &level) ? MemoryPressure(rawValue: Int(level)) : nil
        return MemoryBreakdown(parts: parts, pressure: pressure)
    }

    public func coreTicks() -> [CPUTicks] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(Self.host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info
        else {
            return []
        }
        // The kernel hands out a copy in this task's memory.
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let states = Int(CPU_STATE_MAX)
        return (0 ..< Int(count)).map { cpu in
            func ticks(_ state: Int32) -> UInt32 {
                UInt32(bitPattern: info[cpu * states + Int(state)])
            }
            return CPUTicks(user: ticks(CPU_STATE_USER), system: ticks(CPU_STATE_SYSTEM), idle: ticks(CPU_STATE_IDLE), nice: ticks(CPU_STATE_NICE))
        }
    }

    public func gpus() -> [GPUReading] {
        AppleGPU.current()
    }

    /// Read once: the levels do not change while the Mac runs.
    private static let levels: [CoreLevel] = {
        var count: Int32 = 0
        guard sysctlValue("hw.nperflevels", &count), count > 1 else { return [] }
        var names: [Int: String] = [:]
        var counts: [Int: Int] = [:]
        for level in 0 ..< Int(count) {
            var cores: Int32 = 0
            if sysctlValue("hw.perflevel\(level).logicalcpu", &cores) {
                counts[level] = Int(cores)
            }
            names[level] = sysctlString("hw.perflevel\(level).name")
        }
        return CoreLevels.levels(names: names, counts: counts)
    }()

    public func coreLevels() -> [CoreLevel] {
        Self.levels
    }

    public func diskCounters() -> DiskCounters? {
        LocalDevices.diskCounters()
    }

    public func battery() -> BatteryReading? {
        LocalDevices.battery()
    }

    public func primaryInterface() -> PrimaryInterface? {
        LocalDevices.primaryInterface()
    }

    /// Every user's processes, which only setuid-root ps can see. Its
    /// command lines are not cut when the output is not a terminal.
    public func listAllProcesses() async -> String? {
        let output = await ProcessRunner.run(
            "/bin/ps",
            arguments: ["-Ao", "pid,user,pcpu,pmem,rss,etime,command", "-r"],
            timeout: CommandRunner.timeout
        )
        return output.isEmpty ? nil : output
    }

    public func interfaceCounters() -> [String: InterfaceCounters] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [:] }
        defer { freeifaddrs(first) }
        var counters: [String: InterfaceCounters] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            // One AF_LINK entry per interface carries its if_data.
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK),
                  let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self)
            else {
                continue
            }
            let lastChange = Int64(data.pointee.ifi_lastchange.tv_sec) * 1_000_000 + Int64(data.pointee.ifi_lastchange.tv_usec)
            counters[String(cString: entry.pointee.ifa_name)] = InterfaceCounters(
                received: data.pointee.ifi_ibytes,
                sent: data.pointee.ifi_obytes,
                lastChange: lastChange
            )
        }
        return counters
    }

    /// The mounts `df` would list, minus the pseudo ones MachineStatus also
    /// drops: devfs, and anything without blocks (autofs maps). The list
    /// comes from getfsstat with MNT_NOWAIT, which never waits on a file
    /// server. Its figures are the kernel's cached ones, so the mounts
    /// `DiskFilter` keeps are read again with statfs and getattrlist, local
    /// ones only: a network mount whose server is gone could block those.
    public func disks() -> [DiskUsage] {
        let mounts = Self.mounts()
        let shown = Set(DiskFilter.shown(mounts.compactMap { Self.disk($0) }).map(\.mountPoint))
        return mounts.compactMap { mount -> DiskUsage? in
            guard let disk = Self.disk(mount), shown.contains(disk.mountPoint) else { return nil }
            guard mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return disk }
            var fresh = statfs()
            guard statfs(disk.mountPoint, &fresh) == 0 else { return disk }
            return Self.disk(fresh, spaceUsed: Self.spaceUsed(disk.mountPoint)) ?? disk
        }
    }

    public func system() -> SystemReading {
        var loads = [Double](repeating: 0, count: 3)
        let loadCount = getloadavg(&loads, 3)
        var boot = timeval()
        let uptime = Self.sysctlValue("kern.boottime", &boot)
            ? max(0, Date().timeIntervalSince1970 - (Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000))
            : ProcessInfo.processInfo.systemUptime
        return SystemReading(
            hostname: Self.hostname(),
            release: Self.release,
            cores: Self.logicalCPUs,
            uptimeSeconds: uptime,
            load1: loadCount == 3 ? loads[0] : 0,
            load5: loadCount == 3 ? loads[1] : 0,
            load15: loadCount == 3 ? loads[2] : 0
        )
    }

    /// Every process this user may inspect. macOS answers
    /// PROC_PIDTASKINFO for another user's process (WindowServer,
    /// kernel_task, root daemons) only to root, so only this user's are
    /// listed (a third fewer calls on a Mac with a thousand processes, the
    /// same processes read); ps can list the others because it is setuid
    /// root.
    public func processTimes() -> ProcessTimes {
        let uid = UInt32(getuid())
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard estimate > 0 else { return [:] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(estimate) / MemoryLayout<pid_t>.stride + 64)
        let filled = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_UID_ONLY), uid, buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return [:] }
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        var info = proc_taskinfo()
        var times = ProcessTimes(minimumCapacity: Int(filled) / MemoryLayout<pid_t>.stride)
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride) where pid > 0 {
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size {
                times[pid] = ProcessSample(cpuTime: info.pti_total_user &+ info.pti_total_system, residentBytes: info.pti_resident_size)
            }
        }
        return times
    }

    /// From `proc_pid_rusage`, which answers for this user's processes
    /// only, as PROC_PIDTASKINFO does.
    public func processDiskBytes() -> [Int32: DiskCounters] {
        let uid = UInt32(getuid())
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard estimate > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) / MemoryLayout<pid_t>.stride + 64)
        let filled = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_UID_ONLY), uid, buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return [:] }
        var bytes: [Int32: DiskCounters] = [:]
        var info = rusage_info_v2()
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride) where pid > 0 {
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            if status == 0 {
                bytes[pid] = DiskCounters(read: info.ri_diskio_bytesread, written: info.ri_diskio_byteswritten)
            }
        }
        return bytes
    }

    /// The executable's file name, as ps's `comm` column shows it, and the
    /// owner's name.
    public func processDetails(pid: Int32) -> ProcessDetails? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let command: String
        var executable: String?
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            executable = Self.string(path)
            command = URL(fileURLWithPath: Self.string(path)).lastPathComponent
        } else {
            var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return nil }
            command = Self.string(name)
        }
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        let user = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size ? userName(info.pbsi_uid) : ""
        return ProcessDetails(command: command, user: user, path: executable)
    }

    public func now() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    public func sleep(seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    // MARK: - Helpers

    private func userName(_ uid: uid_t) -> String {
        if let name = userNames[uid] { return name }
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4_096)
        let name = getpwuid_r(uid, &record, &buffer, buffer.count, &result) == 0 && result != nil
            ? String(cString: record.pw_name)
            : String(uid)
        userNames[uid] = name
        return name
    }

    /// What /bin/hostname prints. ProcessInfo.hostName goes through the
    /// resolver instead and comes back lowercased.
    private static func hostname() -> String {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&name, name.count - 1) == 0 else { return "" }
        return string(name)
    }

    private static func mounts() -> [statfs] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        // Room for a mount that appears between the two calls.
        var mounts: [statfs] = Array(repeating: statfs(), count: Int(count) + 4)
        let filled = mounts.withUnsafeMutableBufferPointer { buffer in
            getfsstat(buffer.baseAddress, Int32(buffer.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        return filled > 0 ? Array(mounts.prefix(Int(filled))) : []
    }

    /// One mount in df's terms: the size is all blocks, available is what a
    /// user without root may still write, and used is the volume's own use
    /// when the file system reports it (`spaceUsed`). APFS volumes share
    /// their container's blocks, so blocks less free blocks counts every
    /// volume in the container (the system, VM and Preboot volumes too);
    /// macOS's df shows the volume's own, as this does.
    private static func disk(_ mount: statfs, spaceUsed: UInt64? = nil) -> DiskUsage? {
        let mountPoint = withUnsafeBytes(of: mount.f_mntonname) { string($0) }
        let type = withUnsafeBytes(of: mount.f_fstypename) { string($0) }
        guard mountPoint.hasPrefix("/"), mount.f_blocks > 0, type != "devfs" else { return nil }
        let blockSize = Double(mount.f_bsize)
        let usedBlocks = mount.f_blocks >= mount.f_bfree ? mount.f_blocks - mount.f_bfree : 0
        return DiskUsage(
            mountPoint: mountPoint,
            sizeBytes: Double(mount.f_blocks) * blockSize,
            usedBytes: spaceUsed.map { Double($0) } ?? Double(usedBlocks) * blockSize,
            freeBytes: Double(mount.f_bavail) * blockSize
        )
    }

    /// The volume's own space in use (`ATTR_VOL_SPACEUSED`), as macOS's df
    /// reads it; nil when the file system does not report it.
    private static func spaceUsed(_ path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        // u_int32 length, attribute_set_t of what came back, off_t used.
        var buffer = [UInt8](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBytes { getattrlist(path, &request, $0.baseAddress, $0.count, 0) }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> UInt64? in
            let returned = raw.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.volattr & attrgroup_t(ATTR_VOL_SPACEUSED) != 0 else { return nil }
            let used = raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int64.self)
            return used >= 0 ? UInt64(used) : nil
        }
    }

    /// Reads a fixed-size sysctl value (an integer or a C struct).
    private static func sysctlValue<Value: BitwiseCopyable>(_ name: String, _ value: inout Value) -> Bool {
        var size = MemoryLayout<Value>.size
        let status = withUnsafeMutableBytes(of: &value) { buffer in
            sysctlbyname(name, buffer.baseAddress, &size, nil, 0)
        }
        return status == 0 && size == MemoryLayout<Value>.size
    }

    /// A string sysctl value; nil when the name does not exist.
    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return string(buffer)
    }

    /// A NUL-terminated C string in `buffer`, or all of it without a NUL.
    private static func string(_ buffer: [CChar]) -> String {
        buffer.withUnsafeBytes { string($0) }
    }

    private static func string(_ bytes: UnsafeRawBufferPointer) -> String {
        let length = bytes.firstIndex(of: 0) ?? bytes.count
        return String(decoding: bytes.prefix(length), as: UTF8.self)
    }
}
