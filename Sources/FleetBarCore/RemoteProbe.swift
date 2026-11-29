import Foundation

/// FleetBar's own commands for a server, run after MachineStatus's monitor
/// script in the same exec channel: one ssh process per round either way.
/// They print after a marker line, so the monitor script's output reaches
/// MachineStatus exactly as it would without them.
enum RemoteProbe {
    static let marker = "<<<FLEETBAR-PROBE>>>"
    static let sectionPrefix = "<<<FB:"
    static let sectionSuffix = ">>>"

    enum Mode: Sendable, Equatable {
        /// The open popover: the busiest processes with their command lines,
        /// for names a person can recognise, the disks' counters and, on a
        /// Mac, the GPU.
        case card
        /// An open detail window: also the processes by memory.
        case detail
    }

    /// What a connection reads once, in its first probe: the CPU's
    /// performance levels (a Mac) and the interface it reaches the network
    /// through.
    struct Once: OptionSet, Sendable {
        let rawValue: Int
        static let levels = Once(rawValue: 1)
        static let interface = Once(rawValue: 2)
    }

    /// One line of POSIX sh, so every login shell can run it wrapped.
    static func script(_ mode: Mode, once: Once = []) -> String {
        let rows = mode == .detail ? 19 : 8
        var darwin = [
            section("cpu"), "ps -Ao pid,user,pcpu,pmem,rss,etime,command -r -ww | head -\(rows)",
            section("gpu"), "ioreg -r -d 1 -w 0 -c IOAccelerator | grep -E '^[ |+-]*\\+-o|\"(PerformanceStatistics|model|gpu-core-count)\" = '",
            section("disk"), "ioreg -r -d 1 -w 0 -c IOBlockStorageDriver | grep '\"Statistics\" = '",
        ]
        var linux = [
            section("cpu"), "ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-pcpu -ww | head -\(rows)",
            section("disk"), "cat /proc/diskstats",
        ]
        if mode == .detail {
            darwin += [section("mem"), "ps -Ao pid,user,pcpu,pmem,rss,etime,command -m -ww | head -\(rows)"]
            linux += [section("mem"), "ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-rss -ww | head -\(rows)"]
        }
        if once.contains(.levels) {
            darwin += [section("levels"), "for l in 0 1 2; do sysctl hw.perflevel$l 2>/dev/null; done"]
        }
        if once.contains(.interface) {
            darwin += [
                section("net"),
                "i=$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}'); echo \"$i $(ipconfig getifaddr \"$i\" 2>/dev/null)\"",
            ]
            linux += [
                section("net"),
                "i=$(ip -o -4 route show default 2>/dev/null | awk '{for(n=1;n<NF;n++) if($n==\"dev\"){print $(n+1); exit}}'); echo \"$i $(ip -o -4 addr show dev \"$i\" scope global 2>/dev/null | awk '{print $4; exit}')\"",
            ]
        }
        return "LC_ALL=C; export LC_ALL; echo '\(marker)'; if [ \"$(uname -s)\" = Darwin ]; then "
            + darwin.joined(separator: "; ")
            + "; else "
            + linux.joined(separator: "; ")
            + "; fi"
    }

    /// The probe wrapped like MachineStatus's commands, for any login
    /// shell, to follow the monitor command after `;`.
    static func command(_ mode: Mode, once: Once = []) -> String {
        "/bin/sh -c '" + script(mode, once: once).replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func section(_ name: String) -> String {
        "echo '\(sectionPrefix)\(name)\(sectionSuffix)'"
    }

    /// The monitor script's output, and the probe's after its marker (nil
    /// when the probe printed nothing).
    static func split(_ output: String) -> (monitor: String, probe: String?) {
        let markerLine = "\n" + marker + "\n"
        if let range = output.range(of: markerLine) {
            return (String(output[..<range.lowerBound]) + "\n", String(output[range.upperBound...]))
        }
        if output.hasPrefix(marker + "\n") {
            return ("", String(output.dropFirst(marker.count + 1)))
        }
        return (output, nil)
    }

    /// The probe's sections by name.
    static func sections(_ probe: String) -> [String: String] {
        var sections: [String: String] = [:]
        var current: String?
        var lines: [Substring] = []
        func flush() {
            if let current { sections[current] = lines.joined(separator: "\n") }
            lines = []
        }
        for line in probe.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(sectionPrefix), line.hasSuffix(sectionSuffix) {
                flush()
                current = String(line.dropFirst(sectionPrefix.count).dropLast(sectionSuffix.count))
            } else {
                lines.append(line)
            }
        }
        flush()
        return sections
    }

    /// Adds what the probe read to a MachineStatus reading: the process
    /// lists with command lines replace MachineStatus's, whose names are
    /// Linux's thread names; a Mac's GPUs join.
    static func apply(_ probe: String, to reading: inout HostReading, mode: Mode) {
        let sections = sections(probe)
        let byCPU = sections["cpu"].map(ProcessListParser.parse) ?? []
        guard !byCPU.isEmpty else { return }
        reading.topProcesses = Array(byCPU.prefix(3))
        let byMemory = sections["mem"].map(ProcessListParser.parse) ?? []
        reading.processTable = ProcessTable(
            byCPU: Array(byCPU.prefix(ProcessTable.limit)),
            byMemory: byMemory.isEmpty ? (reading.processTable?.byMemory ?? []) : Array(byMemory.prefix(ProcessTable.limit)),
            date: reading.date,
            allUsers: true
        )
        if let gpu = sections["gpu"] {
            let gpus = AppleGPU.parse(gpu)
            if !gpus.isEmpty { reading.gpus = gpus }
        }
    }
}

/// The probe scripts as a server receives them, for inspection.
public enum RemoteProbeScripts {
    public static var card: String { RemoteProbe.script(.card) }
    public static var detail: String { RemoteProbe.script(.detail) }
    /// A connection's first probe, which also reads what never changes.
    public static var first: String { RemoteProbe.script(.card, once: [.levels, .interface]) }
}
