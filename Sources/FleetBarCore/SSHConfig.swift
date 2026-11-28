import Foundation

/// Reads the `Host` aliases from ~/.ssh/config for the "add host" menu.
/// Only the names are read; ssh itself applies the rest of the file.
public enum SSHConfig {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/config", directoryHint: .notDirectory)
    }

    /// The aliases in `~/.ssh/config`, or none when there is no such file.
    public static func aliases(at url: URL = SSHConfig.defaultURL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return aliases(in: text)
    }

    /// Every concrete alias of every `Host` line, in file order, once.
    /// Patterns (`*`, `?`) and negations (`!name`) match hosts rather than
    /// name one, so they are left out.
    public static func aliases(in text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let (keyword, arguments) = splitKeyword(line),
                  keyword.caseInsensitiveCompare("Host") == .orderedSame
            else {
                continue
            }
            for pattern in tokens(arguments) where isConcreteAlias(pattern) {
                if seen.insert(pattern).inserted {
                    result.append(pattern)
                }
            }
        }
        return result
    }

    /// ssh_config separates a keyword from its arguments with whitespace
    /// or a single `=`.
    private static func splitKeyword(_ line: String) -> (keyword: Substring, arguments: Substring)? {
        guard let end = line.firstIndex(where: { $0.isWhitespace || $0 == "=" }) else { return nil }
        var rest = line[end...].drop(while: \.isWhitespace)
        if rest.first == "=" {
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        }
        return (line[..<end], rest)
    }

    /// Whitespace-separated words; double quotes keep a word together.
    private static func tokens(_ text: Substring) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" {
                quoted.toggle()
            } else if character.isWhitespace, !quoted {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static func isConcreteAlias(_ pattern: String) -> Bool {
        !pattern.contains("*") && !pattern.contains("?") && !pattern.hasPrefix("!") && HostEntry.isValidAlias(pattern)
    }
}
