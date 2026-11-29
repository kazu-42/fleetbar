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
        /// for names a person can recognise.
        case card
        /// An open detail window: also the processes by memory and, on a
        /// Mac, the GPU.
        case detail
    }

    /// One line of POSIX sh, so every login shell can run it wrapped.
    static func script(_ mode: Mode) -> String {
        let rows = mode == .detail ? 19 : 8
        var darwin = [section("cpu"), "ps -Ao pid,user,pcpu,pmem,rss,etime,command -r -ww | head -\(rows)"]
        var linux = [section("cpu"), "ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-pcpu -ww | head -\(rows)"]
        if mode == .detail {
            darwin += [
                section("mem"), "ps -Ao pid,user,pcpu,pmem,rss,etime,command -m -ww | head -\(rows)",
                section("gpu"), "ioreg -r -d 1 -w 0 -c IOAccelerator | grep -E '^[ |+-]*\\+-o|\"(PerformanceStatistics|model|gpu-core-count)\" = '",
            ]
            linux += [section("mem"), "ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-rss -ww | head -\(rows)"]
        }
        return "LC_ALL=C; export LC_ALL; echo '\(marker)'; if [ \"$(uname -s)\" = Darwin ]; then "
            + darwin.joined(separator: "; ")
            + "; else "
            + linux.joined(separator: "; ")
            + "; fi"
    }

    /// The probe wrapped like MachineStatus's commands, for any login
    /// shell, to follow the monitor command after `;`.
    static func command(_ mode: Mode) -> String {
        "/bin/sh -c '" + script(mode).replacingOccurrences(of: "'", with: "'\\''") + "'"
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
        if mode == .detail, let gpu = sections["gpu"] {
            let gpus = AppleGPU.parse(gpu)
            if !gpus.isEmpty { reading.gpus = gpus }
        }
    }
}

/// The probe scripts as a server receives them, for inspection.
public enum RemoteProbeScripts {
    public static var card: String { RemoteProbe.script(.card) }
    public static var detail: String { RemoteProbe.script(.detail) }
}
