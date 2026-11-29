import FleetBarAgentKit
import Foundation

/// Turns what ps reports into a name a person can recognise.
public enum ProcessName {
    /// The executable's file name, from the full command line when there is
    /// one (see `ProcessNames.display`, which the Linux agent names its
    /// processes with too).
    public static func display(commandLine: String?, comm: String? = nil) -> String {
        ProcessNames.display(commandLine: commandLine, comm: comm)
    }
}

/// Reads the process listings of the detail probes:
///
///     ps -eo pid,user,pcpu,pmem,rss,etimes,args --sort=-pcpu   (Linux, procps)
///     ps -Ao pid,user,pcpu,pmem,rss,etime,command -r           (macOS)
///
/// Columns are found by the header (PID USER %CPU %MEM RSS ELAPSED
/// COMMAND); the command is everything after the sixth column and keeps
/// its spaces. RSS is in KiB. procps' `etimes` is seconds, BSD's `etime`
/// `[[dd-]hh:]mm:ss`.
public enum ProcessListParser {
    /// Probe processes (the ps, the head, the shell that runs them) are left
    /// out: they would list themselves.
    static let ownProbeMarkers = ["<<<FLEETBAR-PROBE>>>", "RAYON_KERNEL"]
    static let ownProbePrefixes = ["ps -eo pid,user,pcpu", "ps -Ao pid,user,pcpu", "/bin/ps -Ao pid,user,pcpu", "head -"]

    public static func parse(_ text: String) -> [ProcessUsage] {
        var rows: [ProcessUsage] = []
        var sawHeader = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !sawHeader {
                sawHeader = line.hasPrefix("PID ") && (line.hasSuffix("COMMAND") || line.hasSuffix("ARGS") || line.hasSuffix("CMD"))
                continue
            }
            if let row = parseRow(line) {
                rows.append(row)
            }
        }
        return rows
    }

    static func parseRow(_ line: String) -> ProcessUsage? {
        var fields: [Substring] = []
        var rest = Substring(line)
        for _ in 0 ..< 6 {
            rest = rest.drop(while: { $0 == " " })
            guard let end = rest.firstIndex(of: " ") else { return nil }
            fields.append(rest[..<end])
            rest = rest[end...]
        }
        let commandLine = rest.trimmingCharacters(in: .whitespaces)
        guard let pid = Int(fields[0]),
              let cpu = Double(fields[2]),
              let memory = Double(fields[3]),
              let residentKiB = Double(fields[4]),
              !commandLine.isEmpty
        else {
            return nil
        }
        if ownProbeMarkers.contains(where: commandLine.contains) || ownProbePrefixes.contains(where: commandLine.hasPrefix) {
            return nil
        }
        return ProcessUsage(
            pid: pid,
            command: ProcessName.display(commandLine: commandLine),
            user: String(fields[1]),
            cpuPercent: cpu,
            residentBytes: residentKiB * 1024,
            memoryPercent: memory,
            commandLine: commandLine,
            elapsedSeconds: parseElapsed(fields[5])
        )
    }

    /// `etimes` seconds ("3600") or `etime` ("01:02", "03:04:05",
    /// "2-03:04:05").
    public static func parseElapsed(_ token: Substring) -> Double? {
        if let seconds = Double(token) { return seconds }
        var days = 0.0
        var clock = token
        if let dash = token.firstIndex(of: "-") {
            guard let value = Double(token[..<dash]) else { return nil }
            days = value
            clock = token[token.index(after: dash)...]
        }
        let parts = clock.split(separator: ":").map { Double($0) }
        guard (2 ... 3).contains(parts.count), parts.allSatisfy({ $0 != nil }) else { return nil }
        let seconds = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        return days * 86_400 + seconds
    }
}
