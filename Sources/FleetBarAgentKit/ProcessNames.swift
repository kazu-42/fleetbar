/// Turns a process's command line into a name a person can recognise. The
/// Linux agent names its processes with it and FleetBar names those `ps`
/// lists the same way (`ProcessName`), so a host reads the same through
/// either path.
public enum ProcessNames {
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
        let line = trimmed(commandLine ?? "")
        if line.hasPrefix("["), line.hasSuffix("]"), line.count > 2 {
            return String(line.dropFirst().dropLast())
        }
        if let range = line.ranges(of: "/Contents/MacOS/").last {
            var name = line[range.upperBound...]
            if let option = name.firstRange(of: " -") {
                name = name[..<option.lowerBound]
            }
            let bundled = trimmed(name)
            if !bundled.isEmpty { return String(bundled) }
        }
        if let first = line.split(separator: " ", maxSplits: 1).first {
            var name = first.split(separator: "/").last ?? first
            if name.hasPrefix("-") { name = name.dropFirst() }
            if name.hasSuffix(":") { name = name.dropLast() }
            if !name.isEmpty { return String(name) }
        }
        let fallback = trimmed(comm ?? "")
        if let last = fallback.split(separator: "/").last {
            return String(last)
        }
        return fallback.isEmpty ? "?" : String(fallback)
    }

    /// Without the spaces and tabs (any horizontal white space) around it,
    /// as Foundation's `.whitespaces` trims.
    static func trimmed<Text: StringProtocol>(_ text: Text) -> Text.SubSequence {
        let isSpace: (Character) -> Bool = { $0.isWhitespace && !$0.isNewline }
        guard let start = text.firstIndex(where: { !isSpace($0) }), let end = text.lastIndex(where: { !isSpace($0) }) else {
            return text[text.endIndex...]
        }
        return text[start ... end]
    }
}
