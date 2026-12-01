#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// A server's recorder (`fleetbar-agent record`): while FleetBar does not read
// the host (the Mac asleep, away or off), a user service on the host reads it
// every ten minutes and keeps a ten-minute bucket in the history files'
// format. FleetBar fetches the buckets when it connects again and merges them
// where it has nothing of its own. Counters (CPU time, bytes through the
// network and the disks) give the exact average over each interval, so a
// bucket's least and most are its mean; load, memory and swap are read at the
// moment. No process lists.

/// What the recorder reads every ten minutes.
public struct RecorderSample: Sendable, Equatable {
    /// Wall-clock time of the reading.
    public var date: Date
    /// When the host booted, in whole seconds since 1970: counters start
    /// again at a boot.
    public var bootTime: Int64?
    public var cpu: RecorderCPUTicks?
    /// Bytes each physical interface received (in) and sent (out).
    public var interfaces: [String: RecorderCounter]
    /// Bytes the disks read (in) and wrote (out).
    public var disk: RecorderCounter?
    /// The load averages over 1, 5 and 15 minutes.
    public var load: [Double]
    public var memoryUsed: Double?
    public var memoryTotal: Double?
    public var swapUsed: Double?

    public init(
        date: Date,
        bootTime: Int64? = nil,
        cpu: RecorderCPUTicks? = nil,
        interfaces: [String: RecorderCounter] = [:],
        disk: RecorderCounter? = nil,
        load: [Double] = [],
        memoryUsed: Double? = nil,
        memoryTotal: Double? = nil,
        swapUsed: Double? = nil
    ) {
        self.date = date
        self.bootTime = bootTime
        self.cpu = cpu
        self.interfaces = interfaces
        self.disk = disk
        self.load = load
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.swapUsed = swapUsed
    }
}

/// CPU time by state, in ticks, summed over the CPUs.
public struct RecorderCPUTicks: Sendable, Equatable {
    public var user: UInt64
    public var nice: UInt64
    public var system: UInt64
    public var idle: UInt64
    /// Linux only.
    public var ioWait: UInt64?
    /// Linux's irq, softirq and steal: in the total, in no part.
    public var other: UInt64
    /// A Mac's ticks are 32 bits wide and wrap (every 41 days on a
    /// twelve-core Mac); Linux's are 64.
    public var bits: Int

    public init(user: UInt64, nice: UInt64, system: UInt64, idle: UInt64, ioWait: UInt64? = nil, other: UInt64 = 0, bits: Int = 64) {
        self.user = user
        self.nice = nice
        self.system = system
        self.idle = idle
        self.ioWait = ioWait
        self.other = other
        self.bits = bits
    }
}

/// Two byte counters, in and out, and their width.
public struct RecorderCounter: Sendable, Equatable {
    public var inbound: UInt64
    public var outbound: UInt64
    public var bits: Int

    public init(inbound: UInt64, outbound: UInt64, bits: Int = 64) {
        self.inbound = inbound
        self.outbound = outbound
        self.bits = bits
    }
}

/// Turns the recorder's samples into ten-minute buckets.
public struct HistoryRecorder: Sendable {
    /// An interval longer than this (the host suspended, the clock set
    /// forward, the recorder held up) gives no bucket: its averages would
    /// smear a stretch nobody saw. The next interval starts from it.
    public static let longestInterval: TimeInterval = 900

    public private(set) var previous: RecorderSample?

    public init() {}

    /// How much a counter grew. A 32-bit counter that went back wrapped
    /// once; a 64-bit one that went back started again (an interface made
    /// anew, a disk removed) and tells nothing.
    public static func growth(from earlier: UInt64, to later: UInt64, bits: Int) -> UInt64? {
        if later >= earlier { return later - earlier }
        guard bits < 64 else { return nil }
        let modulus = UInt64(1) << UInt64(bits)
        guard earlier < modulus, later < modulus else { return nil }
        return modulus - earlier + later
    }

    /// The bucket of the interval since the previous sample, or nil: the
    /// first sample, an interval too long or going back in time. The
    /// interval belongs to the bucket its middle falls in.
    public mutating func record(_ sample: RecorderSample) -> HistoryBucket? {
        defer { previous = sample }
        guard let previous else { return nil }
        let elapsed = sample.date.timeIntervalSince(previous.date)
        guard elapsed > 0, elapsed <= Self.longestInterval else { return nil }
        var values: [(HistorySeries, Double)] = []
        // After a boot every counter started again; only the moment's
        // values tell anything.
        let sameBoot = previous.bootTime == nil || sample.bootTime == nil || previous.bootTime == sample.bootTime
        if sameBoot {
            if let earlier = previous.cpu, let later = sample.cpu {
                values += Self.cpu(earlier, later)
            }
            values += Self.network(previous.interfaces, sample.interfaces, seconds: elapsed)
            if let earlier = previous.disk, let later = sample.disk,
               let read = Self.growth(from: earlier.inbound, to: later.inbound, bits: later.bits),
               let written = Self.growth(from: earlier.outbound, to: later.outbound, bits: later.bits)
            {
                values += [(.diskRead, Double(read) / elapsed), (.diskWrite, Double(written) / elapsed)]
            }
        }
        if sample.load.count == 3 {
            values += [(.load1, sample.load[0]), (.load5, sample.load[1]), (.load15, sample.load[2])]
        }
        if let used = sample.memoryUsed { values.append((.memoryUsed, used)) }
        if let total = sample.memoryTotal { values.append((.memoryTotal, total)) }
        if let swap = sample.swapUsed { values.append((.swapUsed, swap)) }
        guard !values.isEmpty else { return nil }
        values.append((.roundSpacing, elapsed))
        var bucket = HistoryBucket(start: previous.date.addingTimeInterval(elapsed / 2), tier: .tenMinutes, source: .recorder)
        bucket.add(answered: true, values: values)
        return bucket
    }

    /// Busy time and its parts over every tick, as FleetBar's rounds take
    /// them: user, system, nice and (Linux) I/O wait are busy.
    static func cpu(_ earlier: RecorderCPUTicks, _ later: RecorderCPUTicks) -> [(HistorySeries, Double)] {
        let bits = later.bits
        guard let user = growth(from: earlier.user, to: later.user, bits: bits),
              let nice = growth(from: earlier.nice, to: later.nice, bits: bits),
              let system = growth(from: earlier.system, to: later.system, bits: bits),
              let idle = growth(from: earlier.idle, to: later.idle, bits: bits),
              let other = growth(from: earlier.other, to: later.other, bits: bits)
        else {
            return []
        }
        var ioWait: UInt64?
        if let then = earlier.ioWait, let now = later.ioWait {
            guard let grown = growth(from: then, to: now, bits: bits) else { return [] }
            ioWait = grown
        }
        let total = Double(user + nice + system + idle + other + (ioWait ?? 0))
        guard total > 0 else { return [] }
        func share(_ ticks: UInt64) -> Double { Double(ticks) / total * 100 }
        let busy = min(100, share(user + nice + system + (ioWait ?? 0)))
        var values: [(HistorySeries, Double)] = [(.cpu, busy), (.cpuUser, share(user)), (.cpuSystem, share(system)), (.cpuNice, share(nice))]
        if let ioWait {
            values.append((.cpuIOWait, share(ioWait)))
        }
        return values
    }

    /// Bytes per second over the physical interfaces both samples have,
    /// each differenced on its own: an interface that came or went changes
    /// nothing, one that started again is left out.
    static func network(_ earlier: [String: RecorderCounter], _ later: [String: RecorderCounter], seconds: Double) -> [(HistorySeries, Double)] {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var counted = false
        for (device, now) in later where FleetFilters.isPhysical(device) {
            guard let then = earlier[device],
                  let inbound = growth(from: then.inbound, to: now.inbound, bits: now.bits),
                  let outbound = growth(from: then.outbound, to: now.outbound, bits: now.bits)
            else {
                continue
            }
            received += inbound
            sent += outbound
            counted = true
        }
        guard counted else { return [] }
        return [(.receive, Double(received) / seconds), (.transmit, Double(sent) / seconds)]
    }
}

/// The recorder's buckets between their writes: kept in memory and
/// appended to the files once an hour, when the service stops and when
/// FleetBar asks (it is about to read them).
public struct RecorderBuffer: Sendable {
    public private(set) var pending: [HistoryBucket] = []
    /// The newest bucket recorded, written or not.
    public private(set) var newest: Date?

    public init(newest: Date? = nil) {
        self.newest = newest
    }

    /// Adds a bucket (to the pending one of the same start, when the test
    /// interval puts several in one) and tells whether an hour is over: the
    /// bucket ends on the hour, or the pending ones span another hour.
    public mutating func add(_ bucket: HistoryBucket) -> Bool {
        if var last = pending.last, last.start == bucket.start {
            last.merge(bucket)
            pending[pending.count - 1] = last
        } else {
            pending.append(bucket)
        }
        newest = max(newest ?? bucket.start, bucket.start)
        guard let first = pending.first else { return false }
        let hour = Int64(first.start.timeIntervalSince1970) / 3_600
        return Int64(bucket.end.timeIntervalSince1970) % 3_600 == 0 || Int64(bucket.start.timeIntervalSince1970) / 3_600 != hour
    }

    /// Hands over the pending buckets to be written.
    public mutating func take() -> [HistoryBucket] {
        defer { pending.removeAll() }
        return pending
    }

    /// Puts back buckets that could not be written, ahead of newer ones.
    public mutating func restore(_ buckets: [HistoryBucket]) {
        pending = buckets + pending
    }
}

extension RecorderSample {
    /// A Linux server's reading, from the files its rounds read too.
    public static func linux(_ system: any LinuxSystem, now: Date = Date()) -> RecorderSample {
        let stat = system.read("/proc/stat")
        let cpu = stat.flatMap { LinuxProc.parseStat($0).summary }.map {
            RecorderCPUTicks(user: $0.user, nice: $0.nice, system: $0.system, idle: $0.idle, ioWait: $0.ioWait, other: $0.irq + $0.softIRQ + $0.steal)
        }
        var interfaces: [String: RecorderCounter] = [:]
        for (device, counters) in LinuxProc.parseNetDev(system.read("/proc/net/dev") ?? "") where FleetFilters.isPhysical(device) {
            interfaces[device] = RecorderCounter(inbound: counters.received, outbound: counters.sent)
        }
        let memory = system.read("/proc/meminfo").flatMap(LinuxProc.parseMeminfo)
        return RecorderSample(
            date: now,
            bootTime: stat.flatMap(LinuxProc.parseBootTime),
            cpu: cpu,
            interfaces: interfaces,
            disk: system.read("/proc/diskstats").flatMap(LinuxProc.parseDiskstats).map { RecorderCounter(inbound: $0.read, outbound: $0.written) },
            load: LinuxProc.parseLoadavg(system.read("/proc/loadavg") ?? ""),
            memoryUsed: memory?.used,
            memoryTotal: memory?.total,
            swapUsed: memory.map { max(0, $0.swapTotal - $0.swapFree) }
        )
    }
}
