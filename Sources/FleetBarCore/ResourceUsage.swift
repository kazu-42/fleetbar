import Darwin

/// One process's CPU time and wake-ups from `proc_pid_rusage`, the
/// counters Activity Monitor shows. `--bench` reads its own;
/// scripts/rusage.swift reads another process's the same way.
public struct ResourceUsage: Sendable, Equatable {
    /// CPU time the process itself ran, in seconds.
    public var userSeconds: Double
    public var systemSeconds: Double
    /// CPU time of its children that have exited and been reaped.
    public var childUserSeconds: Double
    public var childSystemSeconds: Double
    /// Times an interrupt (a timer, I/O) woke one of its threads.
    public var interruptWakeups: UInt64
    /// The wake-ups that brought the CPU package out of idle: Activity
    /// Monitor's "Idle Wake Ups".
    public var idleWakeups: UInt64
    /// The interrupt wake-ups of its reaped children.
    public var childInterruptWakeups: UInt64

    public init(
        userSeconds: Double,
        systemSeconds: Double,
        childUserSeconds: Double,
        childSystemSeconds: Double,
        interruptWakeups: UInt64,
        idleWakeups: UInt64,
        childInterruptWakeups: UInt64 = 0
    ) {
        self.userSeconds = userSeconds
        self.systemSeconds = systemSeconds
        self.childUserSeconds = childUserSeconds
        self.childSystemSeconds = childSystemSeconds
        self.interruptWakeups = interruptWakeups
        self.idleWakeups = idleWakeups
        self.childInterruptWakeups = childInterruptWakeups
    }

    /// Everything it ran, its reaped children included.
    public var totalSeconds: Double { ownSeconds + childSeconds }

    public var ownSeconds: Double { userSeconds + systemSeconds }
    public var childSeconds: Double { childUserSeconds + childSystemSeconds }

    /// The counters of `pid` now; nil when the process is gone or belongs
    /// to another user.
    public static func current(pid: pid_t = getpid()) -> ResourceUsage? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        return ResourceUsage(
            userSeconds: MachTime.seconds(info.ri_user_time),
            systemSeconds: MachTime.seconds(info.ri_system_time),
            childUserSeconds: MachTime.seconds(info.ri_child_user_time),
            childSystemSeconds: MachTime.seconds(info.ri_child_system_time),
            interruptWakeups: info.ri_interrupt_wkups,
            idleWakeups: info.ri_pkg_idle_wkups,
            childInterruptWakeups: info.ri_child_interrupt_wkups
        )
    }

    /// The counters of `pid`'s children still running, summed: what they
    /// have used so far and will hand to `pid` when they are reaped.
    public static func liveChildren(of pid: pid_t = getpid()) -> ResourceUsage {
        var children = [pid_t](repeating: 0, count: 512)
        let count = Int(proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.stride)))
        var sum = ResourceUsage(userSeconds: 0, systemSeconds: 0, childUserSeconds: 0, childSystemSeconds: 0, interruptWakeups: 0, idleWakeups: 0)
        for child in children.prefix(max(0, count)) where child > 0 {
            guard let usage = current(pid: child) else { continue }
            sum.userSeconds += usage.userSeconds
            sum.systemSeconds += usage.systemSeconds
            sum.childUserSeconds += usage.childUserSeconds
            sum.childSystemSeconds += usage.childSystemSeconds
            sum.interruptWakeups += usage.interruptWakeups
            sum.idleWakeups += usage.idleWakeups
            sum.childInterruptWakeups += usage.childInterruptWakeups
        }
        return sum
    }

    /// What the process used between `earlier` and this reading.
    public func since(_ earlier: ResourceUsage) -> ResourceUsage {
        ResourceUsage(
            userSeconds: userSeconds - earlier.userSeconds,
            systemSeconds: systemSeconds - earlier.systemSeconds,
            childUserSeconds: childUserSeconds - earlier.childUserSeconds,
            childSystemSeconds: childSystemSeconds - earlier.childSystemSeconds,
            interruptWakeups: interruptWakeups &- earlier.interruptWakeups,
            idleWakeups: idleWakeups &- earlier.idleWakeups,
            childInterruptWakeups: childInterruptWakeups &- earlier.childInterruptWakeups
        )
    }
}

/// Mach absolute time, the unit `proc_pid_rusage` and `proc_pidinfo`
/// report CPU time in: 125/3 ns on Apple silicon, 1 ns on Intel.
public enum MachTime {
    public static let nanosecondsPerUnit: Double = {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else { return 1 }
        return Double(timebase.numer) / Double(timebase.denom)
    }()

    public static func seconds(_ units: UInt64) -> Double {
        Double(units) * nanosecondsPerUnit / 1_000_000_000
    }
}
