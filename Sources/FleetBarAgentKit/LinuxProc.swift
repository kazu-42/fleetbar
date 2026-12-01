// Parsers for the Linux files the agent reads: /proc, /sys and /etc. Each
// takes the file's text and returns plain values; nothing here touches the
// file system, so the tests read fixtures on any platform.

/// One `cpu` row of /proc/stat, in clock ticks.
public struct LinuxCPUCounters: Sendable, Equatable {
    public var user: UInt64
    public var nice: UInt64
    public var system: UInt64
    public var idle: UInt64
    public var ioWait: UInt64
    public var irq: UInt64
    public var softIRQ: UInt64
    public var steal: UInt64

    public init(user: UInt64, nice: UInt64, system: UInt64, idle: UInt64, ioWait: UInt64 = 0, irq: UInt64 = 0, softIRQ: UInt64 = 0, steal: UInt64 = 0) {
        self.user = user
        self.nice = nice
        self.system = system
        self.idle = idle
        self.ioWait = ioWait
        self.irq = irq
        self.softIRQ = softIRQ
        self.steal = steal
    }

    var total: UInt64 { user + nice + system + idle + ioWait + irq + softIRQ + steal }

    /// The shares since `earlier`, as MachineStatus takes them so a host
    /// reads the same through either path: busy is user, system, iowait
    /// and nice time over every tick, irq, softirq and steal included. nil
    /// when no tick passed or a counter went back.
    public func shares(since earlier: LinuxCPUCounters) -> (busy: Double, user: Double, system: Double, ioWait: Double, nice: Double)? {
        guard total > earlier.total else { return nil }
        let ticks = Double(total - earlier.total)
        func share(_ now: UInt64, _ then: UInt64) -> Double {
            now > then ? Double(now - then) / ticks * 100 : 0
        }
        let user = share(user, earlier.user)
        let system = share(system, earlier.system)
        let ioWait = share(ioWait, earlier.ioWait)
        let nice = share(nice, earlier.nice)
        return (min(100, user + system + ioWait + nice), user, system, ioWait, nice)
    }
}

public struct LinuxMemory: Sendable, Equatable {
    /// In bytes.
    public var total: Double
    public var free: Double
    public var available: Double?
    public var buffers: Double
    /// Cached plus SReclaimable, as MachineStatus counts it.
    public var cached: Double
    public var swapTotal: Double
    public var swapFree: Double

    /// Total less available, or without MemAvailable (kernels before 3.14)
    /// less free, cache and buffers.
    public var used: Double {
        guard total > 0 else { return 0 }
        if let available, available > 0, available <= total {
            return total - available
        }
        return max(0, total - free - cached - buffers)
    }
}

/// One process's line of /proc/<pid>/stat.
public struct LinuxProcessStat: Sendable, Equatable {
    public var pid: Int
    public var comm: String
    /// utime + stime, in clock ticks.
    public var cpuTicks: UInt64
    /// Clock ticks after boot when it started.
    public var startTicks: UInt64
    /// Resident pages.
    public var residentPages: UInt64
}

public enum LinuxProc {
    /// /proc/stat: the summary row and each CPU's row, in order.
    public static func parseStat(_ text: String) -> (summary: LinuxCPUCounters?, cores: [LinuxCPUCounters]) {
        var summary: LinuxCPUCounters?
        var cores: [LinuxCPUCounters] = []
        for line in text.split(separator: "\n") where line.hasPrefix("cpu") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 5 else { continue }
            let counters = fields.dropFirst().compactMap { UInt64($0) }
            guard counters.count == fields.count - 1 else { continue }
            func value(_ index: Int) -> UInt64 { index < counters.count ? counters[index] : 0 }
            let row = LinuxCPUCounters(
                user: value(0), nice: value(1), system: value(2), idle: value(3),
                ioWait: value(4), irq: value(5), softIRQ: value(6), steal: value(7)
            )
            if fields[0] == "cpu" {
                summary = row
            } else if fields[0].dropFirst(3).allSatisfy(\.isNumber) {
                cores.append(row)
            }
        }
        return (summary, cores)
    }

    /// /proc/meminfo, in bytes. nil without MemTotal.
    public static func parseMeminfo(_ text: String) -> LinuxMemory? {
        var values: [Substring: Double] = [:]
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon]
            let rest = line[line.index(after: colon)...].split(separator: " ", omittingEmptySubsequences: true)
            guard let number = rest.first.flatMap({ Double($0) }) else { continue }
            values[key] = rest.count > 1 && rest[1] == "kB" ? number * 1024 : number
        }
        guard let total = values["MemTotal"], total > 0 else { return nil }
        return LinuxMemory(
            total: total,
            free: values["MemFree"] ?? 0,
            available: values["MemAvailable"],
            buffers: values["Buffers"] ?? 0,
            cached: (values["Cached"] ?? 0) + (values["SReclaimable"] ?? 0),
            swapTotal: values["SwapTotal"] ?? 0,
            swapFree: values["SwapFree"] ?? 0
        )
    }

    /// /proc/net/dev: the bytes each interface has received and sent. A
    /// name listed twice is ambiguous and dropped.
    public static func parseNetDev(_ text: String) -> [String: (received: UInt64, sent: UInt64)] {
        var result: [String: (received: UInt64, sent: UInt64)] = [:]
        var duplicates: Set<String> = []
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingSpaces
            let fields = line[line.index(after: colon)...].split(separator: " ", omittingEmptySubsequences: true)
            guard !name.isEmpty, !name.contains("|"), fields.count >= 9,
                  let received = UInt64(fields[0]), let sent = UInt64(fields[8])
            else {
                continue
            }
            let device = String(name)
            if result[device] != nil || duplicates.contains(device) {
                result[device] = nil
                duplicates.insert(device)
            } else {
                result[device] = (received, sent)
            }
        }
        return result
    }

    /// /proc/loadavg: the three averages.
    public static func parseLoadavg(_ text: String) -> [Double] {
        let values = text.split(separator: " ").prefix(3).compactMap { Double($0) }
        return values.count == 3 ? values : []
    }

    /// /proc/stat's `btime`: when the host booted, in seconds since 1970.
    public static func parseBootTime(_ text: String) -> Int64? {
        for line in text.split(separator: "\n") where line.hasPrefix("btime ") {
            return Int64(line.dropFirst("btime ".count).trimmingSpaces)
        }
        return nil
    }

    /// /proc/uptime: seconds since boot.
    public static func parseUptime(_ text: String) -> Double? {
        text.split(separator: " ").first.flatMap { Double($0.trimmingSpaces) }
    }

    /// /proc/<pid>/stat. The name sits in parentheses and may hold spaces
    /// and parentheses itself, so the fields after it are counted from the
    /// last `)`.
    public static func parseProcessStat(_ text: String) -> LinuxProcessStat? {
        var text = text
        return text.withUTF8 { parseProcessStat(UnsafeRawBufferPointer($0)) }
    }

    /// The same from the file's bytes, without splitting it: the agent
    /// reads one per process every round the popover is open.
    public static func parseProcessStat(_ bytes: UnsafeRawBufferPointer) -> LinuxProcessStat? {
        guard let open = bytes.firstIndex(of: UInt8(ascii: "(")), let close = bytes.lastIndex(of: UInt8(ascii: ")")), open < close else {
            return nil
        }
        // "<pid> (": digits, then spaces only.
        var pid = 0
        var digits = 0
        var afterDigits = false
        for index in 0 ..< open {
            let byte = bytes[index]
            if byte >= 0x30, byte <= 0x39, !afterDigits {
                pid = pid * 10 + Int(byte - 0x30)
                digits += 1
            } else if byte == 0x20, digits > 0 {
                afterDigits = true
            } else {
                return nil
            }
        }
        guard digits > 0, digits <= 10 else { return nil }
        // After the name: field 3 (state) is number 0, so utime (14),
        // stime (15), starttime (22) and rss (24) are 11, 12, 19 and 21.
        var values: [Int: UInt64] = [:]
        var field = -1
        var value: UInt64 = 0
        var inField = false
        var numeric = true
        func end() {
            if inField, numeric, field == 11 || field == 12 || field == 19 || field == 21 { values[field] = value }
            inField = false
        }
        var index = close + 1
        while index < bytes.count, field <= 21 {
            let byte = bytes[index]
            if byte == 0x20 || byte == 0x0A {
                end()
            } else {
                if !inField {
                    inField = true
                    field += 1
                    value = 0
                    numeric = true
                }
                if byte >= 0x30, byte <= 0x39 {
                    let (product, overflow) = value.multipliedReportingOverflow(by: 10)
                    value = overflow ? .max : product &+ UInt64(byte - 0x30)
                } else if !(byte == 0x2D && field == 21) {
                    // A negative rss reads as 0; anything else is no number.
                    numeric = false
                }
            }
            index += 1
        }
        end()
        guard let utime = values[11], let stime = values[12], let start = values[19], let rss = values[21] else { return nil }
        let comm = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[(open + 1) ..< close]), as: UTF8.self)
        return LinuxProcessStat(pid: pid, comm: comm, cpuTicks: utime &+ stime, startTicks: start, residentPages: rss)
    }

    /// The effective uid from /proc/<pid>/status ("Uid: real effective …").
    public static func parseEffectiveUID(status text: String) -> UInt32? {
        for line in text.split(separator: "\n") where line.hasPrefix("Uid:") {
            let fields = line.dropFirst(4).split(whereSeparator: { $0 == " " || $0 == "\t" })
            return fields.count >= 2 ? UInt32(fields[1]) : nil
        }
        return nil
    }

    /// /proc/<pid>/io: the bytes the process made the storage layer read
    /// and write.
    public static func parseProcessIO(_ text: String) -> (read: UInt64, written: UInt64)? {
        var read: UInt64?
        var written: UInt64?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("read_bytes:") {
                read = UInt64(line.dropFirst("read_bytes:".count).trimmingSpaces)
            } else if line.hasPrefix("write_bytes:") {
                written = UInt64(line.dropFirst("write_bytes:".count).trimmingSpaces)
            }
        }
        guard let read, let written else { return nil }
        return (read, written)
    }

    /// /proc/<pid>/cmdline: arguments separated by NUL bytes. Empty for a
    /// kernel thread, nil then.
    public static func parseCommandLine(_ bytes: [UInt8], limit: Int = 1024) -> String? {
        var arguments = bytes.split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        guard !arguments.isEmpty else { return nil }
        // A program that rewrote its title into one argument with spaces
        // and stray NULs reads the same.
        var line = arguments.removeFirst()
        for argument in arguments {
            line += " " + argument
        }
        line = String(line.map { $0.isASCII && ($0.asciiValue ?? 0) < 0x20 ? " " : $0 })
        return line.count > limit ? String(line.prefix(limit)) : line
    }

    /// /proc/self/mounts: each mount's device, mount point and type.
    /// Spaces, tabs, newlines and backslashes in names are octal escapes.
    public static func parseMounts(_ text: String) -> [(device: String, mountPoint: String, type: String)] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 3 else { return nil }
            return (unescape(fields[0]), unescape(fields[1]), String(fields[2]))
        }
    }

    /// Filesystems without disk space of their own, which df leaves out.
    public static let pseudoFilesystems: Set<String> = [
        "proc", "sysfs", "devtmpfs", "devpts", "securityfs", "cgroup", "cgroup2", "pstore", "efivarfs",
        "bpf", "autofs", "hugetlbfs", "mqueue", "debugfs", "tracefs", "fusectl", "configfs",
        "binfmt_misc", "nsfs", "rpc_pipefs", "selinuxfs", "ramfs", "squashfs", "overlay",
        "fuse.gvfsd-fuse", "fuse.portal", "nfsd", "rootfs",
    ]

    static func unescape(_ field: Substring) -> String {
        guard field.contains("\\") else { return String(field) }
        var bytes: [UInt8] = []
        var iterator = Array(field.utf8)[...]
        while let byte = iterator.popFirst() {
            if byte == UInt8(ascii: "\\"), iterator.count >= 3,
               let value = UInt8(String(decoding: iterator.prefix(3), as: UTF8.self), radix: 8) {
                bytes.append(value)
                iterator = iterator.dropFirst(3)
            } else {
                bytes.append(byte)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// /proc/diskstats: the bytes whole disks have read and written (fields
    /// 6 and 10 count 512-byte sectors). Partitions, device-mapper, md,
    /// loop, RAM and optical devices would count bytes twice or are no
    /// disks.
    public static func parseDiskstats(_ text: String) -> (read: UInt64, written: UInt64)? {
        var read: UInt64 = 0
        var written: UInt64 = 0
        var found = false
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 10, isWholeDisk(fields[2]),
                  let sectorsRead = UInt64(fields[5]), let sectorsWritten = UInt64(fields[9])
            else {
                continue
            }
            read += sectorsRead * 512
            written += sectorsWritten * 512
            found = true
        }
        return found ? (read, written) : nil
    }

    /// sda, vdb, xvda, hdc, nvme0n1 and mmcblk0, but not sda1, nvme0n1p2,
    /// mmcblk0p1, loop0, dm-0, md127, sr0 or zram0.
    public static func isWholeDisk(_ name: Substring) -> Bool {
        if name.hasPrefix("nvme") {
            let rest = name.dropFirst(4)
            return rest.contains("n") && rest.allSatisfy { $0.isNumber || $0 == "n" }
        }
        if name.hasPrefix("mmcblk") {
            return name.count > 6 && name.dropFirst(6).allSatisfy(\.isNumber)
        }
        for prefix in ["sd", "vd", "xvd", "hd"] where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count)
            return !rest.isEmpty && rest.allSatisfy(\.isLetter)
        }
        return false
    }

    /// /etc/os-release: PRETTY_NAME, else NAME, without quotes.
    public static func parseOSRelease(_ text: String) -> String? {
        var name: String?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("PRETTY_NAME=") {
                return unquote(line.dropFirst("PRETTY_NAME=".count))
            }
            if line.hasPrefix("NAME=") {
                name = unquote(line.dropFirst("NAME=".count))
            }
        }
        return name
    }

    static func unquote(_ value: Substring) -> String {
        var value = value.trimmingSpaces
        if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
            value = value.dropFirst().dropLast()
        }
        return String(value)
    }

    /// /etc/passwd: the name of each uid.
    public static func parsePasswd(_ text: String) -> [UInt32: String] {
        var names: [UInt32: String] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 3, !fields[0].isEmpty, let uid = UInt32(fields[2]), names[uid] == nil else { continue }
            names[uid] = String(fields[0])
        }
        return names
    }

    /// /proc/net/route: the interface of the default IPv4 route with the
    /// lowest metric.
    public static func parseDefaultRoute(_ text: String) -> String? {
        var best: (name: String, metric: Int)?
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            // Iface Destination Gateway Flags RefCnt Use Metric Mask …; RTF_UP is 0x1.
            guard fields.count >= 8, fields[1] == "00000000", fields[7] == "00000000",
                  let flags = Int(fields[3], radix: 16), flags & 1 == 1, let metric = Int(fields[6])
            else {
                continue
            }
            if best == nil || metric < best!.metric {
                best = (String(fields[0]), metric)
            }
        }
        return best?.name
    }

    /// A hwmon temperature file: millidegrees Celsius.
    public static func parseMillidegrees(_ text: String) -> Double? {
        guard let value = Int(text.trimmingSpaces), value > -273_150, value < 250_000 else { return nil }
        return Double(value) / 1000
    }

    /// nvidia-smi's `--query-gpu=name,utilization.gpu,memory.used,memory.total
    /// --format=csv,noheader,nounits`, memory in MiB.
    public static func parseNvidiaSMI(_ text: String) -> [AgentRound.GPU] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: ",").map { $0.trimmingSpaces }
            guard fields.count >= 4, !fields[0].isEmpty else { return nil }
            func number(_ field: Substring) -> Double? { Double(field) }
            return AgentRound.GPU(
                name: String(fields[0]),
                vendor: "nvidia",
                utilization: number(fields[1]),
                memoryUsed: number(fields[2]).map { $0 * 1_048_576 },
                memoryLimit: number(fields[3]).map { $0 * 1_048_576 }
            )
        }
    }
}

extension StringProtocol {
    /// Without leading and trailing spaces, tabs and newlines.
    var trimmingSpaces: SubSequence {
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        guard let start = firstIndex(where: { !isSpace($0) }), let end = lastIndex(where: { !isSpace($0) }) else {
            return self[endIndex...]
        }
        return self[start ... end]
    }
}
