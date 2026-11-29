import Foundation

/// Turns what ps reports into a name a person can recognise.
public enum ProcessName {
    /// The executable's file name, from the full command line when there is
    /// one. Linux's `comm` is the main thread's name, which a program may
    /// rename (Node.js calls it "MainThread"), so the command line wins:
    ///
    /// - `[kworker/0:1]`, a kernel thread, keeps its name without brackets.
    /// - A Mac app bundle's executable may have spaces in its path, so the
    ///   name runs from after the last `/Contents/MacOS/` to the first
    ///   option (` -`).
    /// - Otherwise the first word's last path component, without the `-` a
    ///   login shell gets and the `:` daemons such as sshd add to their
    ///   rewritten titles.
    /// - With no command line, `comm`'s last path component (macOS reports
    ///   the executable's path there).
    public static func display(commandLine: String?, comm: String? = nil) -> String {
        let line = (commandLine ?? "").trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("["), line.hasSuffix("]"), line.count > 2 {
            return String(line.dropFirst().dropLast())
        }
        if let range = line.range(of: "/Contents/MacOS/", options: .backwards) {
            var name = line[range.upperBound...]
            if let option = name.range(of: " -") {
                name = name[..<option.lowerBound]
            }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        if let first = line.split(separator: " ", maxSplits: 1).first {
            var name = Substring(first.split(separator: "/").last ?? first)
            if name.hasPrefix("-") { name = name.dropFirst() }
            if name.hasSuffix(":") { name = name.dropLast() }
            if !name.isEmpty { return String(name) }
        }
        let fallback = (comm ?? "").trimmingCharacters(in: .whitespaces)
        if let last = fallback.split(separator: "/").last {
            return String(last)
        }
        return fallback.isEmpty ? "?" : fallback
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
