import Foundation

/// One monitored machine: this Mac, or a `Host` alias from ~/.ssh/config.
/// The alias carries everything ssh needs (keys, Tailscale names, pinned
/// host keys), so FleetBar never stores credentials.
public struct HostEntry: Codable, Hashable, Sendable, Identifiable {
    /// Shown on the card and used by the CLI; unique within hosts.json.
    public var name: String
    /// The ssh destination, normally a `Host` alias; nil means this Mac.
    public var ssh: String?

    public var id: String { name }
    public var isLocal: Bool { ssh == nil }

    public init(name: String, ssh: String? = nil) {
        self.name = name
        self.ssh = ssh
    }

    public static let thisMac = HostEntry(name: "This Mac")

    /// The alias is handed to ssh as its destination (after `--`), so a
    /// leading dash, whitespace or a control character can only be a
    /// mistake or an attempt to smuggle in an option.
    public static func isValidAlias(_ alias: String) -> Bool {
        guard !alias.isEmpty, !alias.hasPrefix("-") else { return false }
        return !alias.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// The host with its name trimmed, or an error when it cannot be
    /// monitored as written.
    public func validated() throws(HostListError) -> HostEntry {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw .invalidName(name)
        }
        if let ssh, !Self.isValidAlias(ssh) {
            throw .invalidAlias(ssh)
        }
        return HostEntry(name: trimmed, ssh: ssh)
    }
}

public enum HostListError: Error, Equatable, CustomStringConvertible {
    case invalidAssignment(String)
    case invalidName(String)
    case invalidAlias(String)
    case duplicateName(String)
    case notFound(String)

    public var description: String {
        switch self {
        case let .invalidAssignment(text):
            "expected NAME=ALIAS, got \"\(text)\""
        case let .invalidName(name):
            "invalid host name \"\(name)\""
        case let .invalidAlias(alias):
            "invalid ssh alias \"\(alias)\" (it must not be empty, start with \"-\" or contain spaces)"
        case let .duplicateName(name):
            "the host name \"\(name)\" is listed more than once"
        case let .notFound(name):
            "no host named \"\(name)\""
        }
    }
}

/// Pure operations on the host list, kept apart from the file so they can
/// be tested without touching ~/Library.
public enum HostList {
    public static let defaultHosts = [HostEntry.thisMac]

    /// Reads hosts.json: a JSON array of `{"name": …, "ssh": …}` objects.
    /// Anything that could not be monitored as written is an error rather
    /// than silently dropped, so a typo shows up instead of a missing card.
    public static func decode(_ data: Data) throws -> [HostEntry] {
        let hosts = try JSONDecoder().decode([HostEntry].self, from: data)
        var seen = Set<String>()
        return try hosts.map { host in
            let host = try host.validated()
            guard seen.insert(host.name).inserted else {
                throw HostListError.duplicateName(host.name)
            }
            return host
        }
    }

    public static func encode(_ hosts: [HostEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(hosts) + Data("\n".utf8)
    }

    /// Parses the CLI's `NAME=ALIAS`. The first `=` splits, since ssh
    /// aliases never contain one.
    public static func parseAssignment(_ text: String) throws(HostListError) -> HostEntry {
        guard let separator = text.firstIndex(of: "=") else {
            throw .invalidAssignment(text)
        }
        let name = String(text[..<separator])
        let alias = String(text[text.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        return try HostEntry(name: name, ssh: alias).validated()
    }

    /// Appends `host`, or updates the target of the host that already has
    /// its name, so adding the same host twice is harmless.
    public static func adding(_ host: HostEntry, to hosts: [HostEntry]) throws(HostListError) -> [HostEntry] {
        let host = try host.validated()
        var hosts = hosts
        if let index = hosts.firstIndex(where: { $0.name == host.name }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        return hosts
    }

    public static func removing(named name: String, from hosts: [HostEntry]) throws(HostListError) -> [HostEntry] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hosts.contains(where: { $0.name == trimmed }) else {
            throw .notFound(trimmed)
        }
        return hosts.filter { $0.name != trimmed }
    }

    /// A name for `base` that no host uses yet: "base", then "base 2", …
    public static func unusedName(_ base: String, in hosts: [HostEntry]) -> String {
        let names = Set(hosts.map(\.name))
        guard names.contains(base) else { return base }
        var suffix = 2
        while names.contains("\(base) \(suffix)") {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }
}

/// hosts.json on disk, in ~/Library/Application Support/FleetBar.
public struct HostStore: Sendable {
    public let url: URL

    public init(url: URL = HostStore.defaultURL) {
        self.url = url
    }

    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "FleetBar/hosts.json", directoryHint: .notDirectory)
    }

    public var directory: URL {
        url.deletingLastPathComponent()
    }

    /// The saved hosts, or just this Mac while nothing has been saved.
    public func load() throws -> [HostEntry] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return HostList.defaultHosts
        }
        return try HostList.decode(data)
    }

    /// Replaces the file in one rename, so a reader (the app's watcher, a
    /// concurrent CLI call) never sees half a list.
    public func save(_ hosts: [HostEntry]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try HostList.encode(hosts).write(to: url, options: .atomic)
    }

    /// Writes the default list when there is no file yet, so there is
    /// something to open in an editor.
    public func createIfMissing() throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try save(HostList.defaultHosts)
    }
}

/// A readable one-line reason for a hosts.json failure.
public func describeHostsError(_ error: any Error) -> String {
    switch error {
    case let error as HostListError:
        return error.description
    case let DecodingError.dataCorrupted(context):
        return context.underlyingError.map { "\($0.localizedDescription)" } ?? context.debugDescription
    case let DecodingError.keyNotFound(key, context):
        return "missing \"\(key.stringValue)\" at \(codingPath(context.codingPath))"
    case let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context):
        return "\(context.debugDescription) at \(codingPath(context.codingPath))"
    default:
        return error.localizedDescription
    }
}

private func codingPath(_ path: [any CodingKey]) -> String {
    path.isEmpty ? "the top level" : path.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
}
