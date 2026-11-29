// fleetbar-agent: FleetBar's reader on a server, started by FleetBar over
// its SSH connection. It opens no port, needs no root, installs no service
// and lives exactly as long as the channel that started it.
//
//     fleetbar-agent stream       the line protocol (see AgentProtocol)
//     fleetbar-agent version      the hello line, then exit
//     fleetbar-agent sshd-usage   the CPU time of the sshd process serving
//                                 this connection, its reaped children
//                                 included (for FleetBar's --bench)

import FleetBarAgentKit
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif
#if os(macOS)
import FleetBarCore
#endif

/// Writes a line to standard output (or, with `descriptor` 2, standard
/// error); false when the channel is gone. Glibc's `stderr` is a global
/// Swift 6 will not read, so errors go to the descriptor too.
func writeLine(_ text: String, to descriptor: Int32 = 1) -> Bool {
    var bytes = Array(text.utf8)
    bytes.append(UInt8(ascii: "\n"))
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
        if written < 0 {
            if errno == EINTR { continue }
            return false
        }
        offset += written
    }
    return true
}

func machine() -> (kernel: String, arch: String) {
    var name = utsname()
    guard uname(&name) == 0 else { return ("unknown", "unknown") }
    func text<T>(_ field: inout T) -> String {
        withUnsafePointer(to: &field) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
    }
    return (text(&name.sysname), text(&name.machine))
}

func hello() -> String {
    let (kernel, arch) = machine()
    return AgentLines.encode(AgentHello(kernel: kernel, arch: arch))
}

func makeSource() -> any AgentRoundSource {
    #if os(macOS)
    LocalAgentSource()
    #else
    LinuxSampler(system: POSIXLinuxSystem())
    #endif
}

func stream() async -> Int32 {
    // A closed channel ends the session through a failed write, not a signal.
    signal(SIGPIPE, SIG_IGN)
    guard writeLine(hello()) else { return 0 }
    let session = AgentSession(source: makeSource())
    var splitter = LineSplitter()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(0, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        // End of input: the channel is gone, and so is the agent.
        guard count > 0 else { return 0 }
        for line in splitter.feed(buffer[0 ..< count]) {
            let reply = switch line {
            case let .success(bytes): await session.reply(to: bytes)
            case let .failure(error): AgentSession.refusal(error)
            }
            guard writeLine(reply) else { return 0 }
        }
    }
}

/// The nearest sshd ancestor: its CPU seconds with its reaped children's
/// (`cpu`), and those of its children still running other than this
/// command's own shell (`live`: an agent's stream). Their sum, read before
/// and after, is what the connection cost the host in between.
func sshdUsage() -> String? {
    #if os(macOS)
    var chain: [pid_t] = []
    var pid = getppid()
    while pid > 1 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafePointer(to: &info.pbi_comm) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
        }
        if name.hasPrefix("sshd") {
            guard let usage = ResourceUsage.current(pid: pid) else { return nil }
            var children = [pid_t](repeating: 0, count: 256)
            let count = Int(proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.stride)))
            let live = children.prefix(max(0, count)).filter { $0 > 0 && !chain.contains($0) }
                .compactMap { ResourceUsage.current(pid: $0) }
                .reduce(0) { $0 + $1.ownSeconds + $1.childSeconds }
            return #"{"pid":\#(pid),"cpu":\#(usage.ownSeconds + usage.childSeconds),"live":\#(live)}"#
        }
        chain.append(pid)
        pid = pid_t(info.pbi_ppid)
    }
    return nil
    #else
    let system = POSIXLinuxSystem()
    func stat(_ pid: Int) -> (name: Substring, fields: [Substring])? {
        guard let text = system.read("/proc/\(pid)/stat"), let close = text.lastIndex(of: ")"),
              let open = text.firstIndex(of: "(")
        else {
            return nil
        }
        return (text[text.index(after: open) ..< close], text[text.index(after: close)...].split(separator: " "))
    }
    // utime, stime, cutime, cstime: fields 14-17.
    func seconds(_ fields: [Substring]) -> Double {
        fields.count > 14 ? fields[11 ... 14].compactMap { Double($0) }.reduce(0, +) / system.clockTicksPerSecond : 0
    }
    var chain: [Int] = []
    var pid = Int(getppid())
    while pid > 1 {
        guard let (name, fields) = stat(pid) else { return nil }
        if name.hasPrefix("sshd") {
            var live = 0.0
            for entry in system.list("/proc") where entry.allSatisfy(\.isNumber) {
                guard let child = Int(entry), !chain.contains(child), let (_, childFields) = stat(child),
                      childFields.count > 1, Int(childFields[1]) == pid
                else {
                    continue
                }
                live += seconds(childFields)
            }
            return #"{"pid":\#(pid),"cpu":\#(seconds(fields)),"live":\#(live)}"#
        }
        guard fields.count > 1, let parent = Int(fields[1]) else { return nil }
        chain.append(pid)
        pid = parent
    }
    return nil
    #endif
}

let arguments = CommandLine.arguments.dropFirst()
switch arguments.first {
case "stream" where arguments.count == 1:
    exit(await stream())
case "version" where arguments.count == 1:
    exit(writeLine(hello()) ? 0 : 1)
case "sshd-usage" where arguments.count == 1:
    guard let line = sshdUsage() else {
        _ = writeLine("fleetbar-agent: no sshd process above this one", to: 2)
        exit(1)
    }
    exit(writeLine(line) ? 0 : 1)
default:
    _ = writeLine("usage: fleetbar-agent stream | version | sshd-usage", to: 2)
    exit(2)
}
