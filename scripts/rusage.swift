// Measures a running process the way `FleetBar --bench` measures itself:
// proc_pid_rusage at both ends of a window gives its own CPU time, the CPU
// time of the children it reaped and its wake-ups. Works for processes of
// the same user. Usage: swift scripts/rusage.swift PID SECONDS
import Darwin
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3, let pid = pid_t(arguments[1]), let seconds = Double(arguments[2]), seconds > 0 else {
    FileHandle.standardError.write(Data("usage: swift scripts/rusage.swift PID SECONDS\n".utf8))
    exit(2)
}

struct Usage {
    var own: Double
    var children: Double
    var interruptWakeups: UInt64
    var idleWakeups: UInt64
}

// proc_pid_rusage counts CPU time in Mach absolute time units (125/3 ns on
// Apple silicon, 1 ns on Intel).
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let nanosecondsPerUnit = Double(timebase.numer) / Double(timebase.denom)

func read(_ pid: pid_t) -> Usage? {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else { return nil }
    func seconds(_ units: UInt64) -> Double { Double(units) * nanosecondsPerUnit / 1_000_000_000 }
    return Usage(
        own: seconds(info.ri_user_time) + seconds(info.ri_system_time),
        children: seconds(info.ri_child_user_time) + seconds(info.ri_child_system_time),
        interruptWakeups: info.ri_interrupt_wkups,
        idleWakeups: info.ri_pkg_idle_wkups
    )
}

func now() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
}

guard let before = read(pid) else {
    FileHandle.standardError.write(Data("cannot read pid \(pid): gone, or another user's\n".utf8))
    exit(1)
}
let start = now()
usleep(useconds_t(seconds * 1_000_000))
guard let after = read(pid) else {
    FileHandle.standardError.write(Data("pid \(pid) went away during the window\n".utf8))
    exit(1)
}
let window = now() - start

var name = [CChar](repeating: 0, count: 256)
proc_name(pid, &name, UInt32(name.count))
let own = after.own - before.own
let children = after.children - before.children
print("\(String(cString: name)) (pid \(pid)) over \(String(format: "%.1f", window)) s")
print(String(format: "own CPU               %8.3f s  %7.3f%% of one core", own, own / window * 100))
print(String(format: "reaped children CPU   %8.3f s  %7.3f%%", children, children / window * 100))
print(String(format: "total                 %8.3f s  %7.3f%%", own + children, (own + children) / window * 100))
print(String(
    format: "wake-ups              %.2f/s interrupt, %.2f/s package idle",
    Double(after.interruptWakeups - before.interruptWakeups) / window,
    Double(after.idleWakeups - before.idleWakeups) / window
))
