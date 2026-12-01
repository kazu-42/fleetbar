import FleetBarAgentKit
import Foundation
import os

/// FleetBar's history on this Mac: each host's minute and ten-minute
/// buckets in `~/Library/Application Support/FleetBar/history/v1/<host>/`,
/// one line appended as each bucket closes (`HistoryFiles`), so a relaunch
/// keeps the last day of minutes and week of ten minutes. Append-only text
/// files rather than a database: a write is one short line at the end of a
/// file, nothing is rewritten and no journal doubles it, a line cut short by
/// a crash is skipped on reading, a late bucket (a server's recorder) is
/// just another line, read back as a bucket of its own, and keeping a day or a week
/// is removing a day's file. The files stay on this Mac: nothing in them
/// goes to the servers.
public final class HistoryStore: @unchecked Sendable {
    public enum Mode: Sendable {
        case write
        /// A `--check-windows` run beside the app: it shows the app's
        /// history but adds nothing, which the app would count twice.
        case readOnly
    }

    public struct Statistics: Sendable, Equatable {
        public var writes = 0
        public var lines = 0
        public var bytes = 0
        /// The writing thread's CPU time.
        public var cpuSeconds = 0.0
    }

    public let directory: URL
    public let mode: Mode
    private let queue = DispatchQueue(label: "local.fleetbar.history", qos: .utility)
    private let counts = OSAllocatedUnfairLock(initialState: Statistics())
    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "history")

    public init(directory: URL = HistoryStore.defaultDirectory, mode: Mode = .write) {
        self.directory = directory
        self.mode = mode
    }

    /// Next to hosts.json, versioned by its layout.
    public static var defaultDirectory: URL {
        HostStore.defaultURL.deletingLastPathComponent().appending(path: "history/v1", directoryHint: .isDirectory)
    }

    /// A host's history follows its ssh destination (This Mac: "local"):
    /// renaming a host keeps it, another destination starts a new one.
    public static func key(for host: HostEntry) -> String {
        host.ssh.map { "ssh:" + $0 } ?? "local"
    }

    /// The folder of a key: readable, safe for any destination, and never
    /// the same for two keys.
    public static func folder(for key: String) -> String {
        guard key != "local" else { return "local" }
        let readable = String(key.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "_" }.prefix(48))
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let hex = String(hash, radix: 16)
        return readable + "-" + String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    func files(_ key: String) -> HistoryFiles {
        HistoryFiles(directory: directory.appending(path: Self.folder(for: key)).path(percentEncoded: false))
    }

    /// Writes `buckets` for `key` in the background.
    public func append(_ buckets: [HistoryBucket], key: String) {
        guard mode == .write, !buckets.isEmpty else { return }
        let files = files(key)
        queue.async { [counts] in
            let started = Self.threadCPUTime()
            do {
                try files.append(buckets) { $0.retention }
            } catch {
                Self.logger.error("Could not write history for \(key, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            let bytes = buckets.reduce(0) { $0 + $1.line.utf8.count + 1 }
            let cpu = Self.threadCPUTime() - started
            counts.withLock { counts in
                counts.writes += 1
                counts.lines += buckets.count
                counts.bytes += bytes
                counts.cpuSeconds += cpu
            }
        }
    }

    /// `key`'s buckets of the last day and week, as a launch reads them.
    /// Reads files: call it off the main thread.
    public func load(key: String, now: Date) -> [HistoryBucket] {
        let files = files(key)
        return HistoryTier.allCases.flatMap { files.read($0, since: now.addingTimeInterval(-$0.retention)) }
    }

    /// A host removed from hosts.json: its history goes too.
    public func remove(key: String) {
        guard mode == .write else { return }
        let files = files(key)
        queue.async {
            files.removeAll()
            Self.logger.info("Removed the history of \(key, privacy: .public)")
        }
    }

    /// Removes the history of every host but `keys`'.
    public func prune(keeping keys: Set<String>) {
        guard mode == .write else { return }
        let keep = Set(keys.map(Self.folder(for:)))
        let directory = directory
        queue.async {
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
            for folder in folders where !keep.contains(folder) && !folder.hasPrefix(".") {
                HistoryFiles(directory: directory.appending(path: folder).path(percentEncoded: false)).removeAll()
                Self.logger.info("Removed the history of a host no longer in hosts.json")
            }
        }
    }

    /// Waits for the writes asked for so far.
    public func flush() {
        queue.sync {}
    }

    public var statistics: Statistics {
        counts.withLock { $0 }
    }

    /// Bytes on disk.
    public var size: Int {
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return folders.reduce(0) { $0 + HistoryFiles(directory: directory.appending(path: $1).path(percentEncoded: false)).size }
    }

    static func threadCPUTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}
