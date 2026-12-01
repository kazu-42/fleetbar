#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// FleetBar's request for the buckets a server's recorder kept, once a
/// stream connects (and again after a reconnect):
///
///     history <id> since=<seconds since 1970>
///
/// The agent asks the recorder to write what it holds, then answers with
/// the ten-minute buckets that start at `since` or later, within the last
/// eight days. Like a round request it is a fixed line: an id of one to
/// nine digits without a leading zero and a time of one to twelve digits.
public struct AgentHistoryRequest: Sendable, Equatable {
    public var id: Int
    /// Seconds since 1970.
    public var since: Int64

    public init(id: Int, since: Int64) {
        self.id = id
        self.since = since
    }

    public static let keyword = "history"

    public var line: String {
        "\(Self.keyword) \(id) since=\(since)"
    }

    public static func parse(_ bytes: some Collection<UInt8>) throws(AgentProtocolError) -> AgentHistoryRequest {
        guard bytes.count <= AgentProtocol.maximumRequestLength else { throw .tooLong }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { throw .notASCII }
        let tokens = String(decoding: bytes, as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false)
        guard tokens.count == 3 else { throw .malformed("expected 3 tokens, got \(tokens.count)") }
        guard tokens[0] == Self.keyword else { throw .malformed("unknown request") }
        func number(_ token: Substring, digits: ClosedRange<Int>) -> Int64? {
            guard digits.contains(token.count), token.allSatisfy({ $0.isASCII && $0.isNumber }),
                  token == "0" || !token.hasPrefix("0")
            else {
                return nil
            }
            return Int64(token)
        }
        guard let id = number(tokens[1], digits: 1 ... 9) else { throw .malformed("bad id") }
        guard tokens[2].hasPrefix("since="), let since = number(tokens[2].dropFirst("since=".count), digits: 1 ... 12) else {
            throw .malformed("bad since")
        }
        return AgentHistoryRequest(id: Int(id), since: since)
    }
}

/// The answer to a history request: the recorder's state and its buckets,
/// each as a line of the history files.
public struct AgentHistory: Codable, Sendable, Equatable {
    /// What the recorder said when asked to write; nil when none answered
    /// (not installed, stopped, or switched off).
    public var recorder: RecorderStatus?
    /// Oldest first.
    public var lines: [String]

    /// Eight days of ten-minute buckets.
    public static let maximumBuckets = 8 * 144
    /// The lines' bytes at most; the oldest go first.
    public static let maximumBytes = 2 << 20
    /// The longest look back.
    public static let maximumAge: TimeInterval = 8 * 86_400

    public init(recorder: RecorderStatus?, lines: [String]) {
        self.recorder = recorder
        self.lines = lines
    }

    /// The recorder's buckets in `directory` from `since` on: at most the
    /// last eight days, `maximumBuckets` of them and `maximumBytes` of
    /// lines, the newest kept.
    public static func read(directory: String, since: Date, now: Date, recorder: RecorderStatus?) -> AgentHistory {
        let start = max(since, now.addingTimeInterval(-maximumAge))
        let buckets = HistoryFiles(directory: directory).read(.tenMinutes, since: start)
            .filter { $0.source == .recorder && $0.start <= now }
            .suffix(maximumBuckets)
        var lines: [String] = []
        var bytes = 0
        for bucket in buckets.reversed() {
            let line = bucket.line
            guard bytes + line.utf8.count <= maximumBytes else { break }
            bytes += line.utf8.count
            lines.append(line)
        }
        return AgentHistory(recorder: recorder, lines: lines.reversed())
    }

    /// The buckets FleetBar takes from an answer: lines that read as a
    /// recorder's ten-minute buckets, from `since` on and over by `now` (a
    /// bucket still filling is left to FleetBar's own rounds); anything
    /// else is dropped.
    public func buckets(since: Date, now: Date) -> [HistoryBucket] {
        lines.prefix(Self.maximumBuckets).compactMap { line in
            guard let bucket = HistoryBucket(line: line, tier: .tenMinutes), bucket.source == .recorder,
                  bucket.start >= HistoryTier.tenMinutes.start(of: since), bucket.end <= now
            else {
                return nil
            }
            return bucket
        }
    }
}
