#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// A folder of history files: one per tier and UTC day,
/// `<tier>-<yyyymmdd>.tsv`, one bucket per line (`HistoryBucket.line`).
/// Lines are only ever appended, so a write is a few hundred bytes at the
/// end of a file and nothing is rewritten; a line cut short by a crash is
/// skipped when read. A day's file goes once the tier no longer keeps any
/// of its buckets. The same folder layout serves FleetBar on the Mac and a
/// server's recorder.
public struct HistoryFiles: Sendable {
    public let directory: String

    public init(directory: String) {
        self.directory = directory
    }

    public enum WriteError: Error, Equatable, Sendable {
        case directory(Int32)
        case file(String, Int32)
    }

    /// Appends `buckets` to their days' files (0600, in a 0700 folder),
    /// then removes the files of their tiers that are older than
    /// `retention` before the newest of them.
    public func append(_ buckets: [HistoryBucket], retention: (HistoryTier) -> TimeInterval) throws(WriteError) {
        guard !buckets.isEmpty else { return }
        try makeDirectory()
        var lines: [String: String] = [:]
        for bucket in buckets {
            lines[Self.fileName(tier: bucket.tier, day: Self.day(of: bucket.start)), default: ""] += bucket.line + "\n"
        }
        for (name, text) in lines.sorted(by: { $0.key < $1.key }) {
            let path = directory + "/" + name
            let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw .file(name, errno) }
            defer { close(descriptor) }
            let bytes = Array(text.utf8)
            var offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw .file(name, errno)
                }
                offset += written
            }
        }
        for tier in Set(buckets.map(\.tier)) {
            guard let newest = buckets.filter({ $0.tier == tier }).map(\.start).max() else { continue }
            removeFiles(of: tier, before: Self.day(of: newest.addingTimeInterval(-retention(tier))))
        }
    }

    /// The buckets of `tier` that start at `since` or later, lines of the
    /// same bucket added up, oldest first (FleetBar's own before a
    /// recorder's of the same stretch, which is a bucket of its own); the
    /// newest `limit` when there are more.
    public func read(_ tier: HistoryTier, since: Date, limit: Int = .max) -> [HistoryBucket] {
        let firstDay = Self.day(of: since)
        var buckets: [BucketKey: HistoryBucket] = [:]
        for (name, day) in files(of: tier) where day >= firstDay {
            guard let text = FleetSystem.readFile(directory + "/" + name, limit: 64 << 20) else { continue }
            for line in text.split(separator: "\n") {
                guard let bucket = HistoryBucket(line: line, tier: tier), bucket.start >= since else { continue }
                let key = BucketKey(start: bucket.start, source: bucket.source)
                // Several lines of one bucket (a round after a restart, a
                // recorder's short test interval) add up.
                if var known = buckets[key] {
                    known.merge(bucket)
                    buckets[key] = known
                } else {
                    buckets[key] = bucket
                }
            }
        }
        let sorted = buckets.values.sorted { ($0.start, $0.source == .rounds ? 0 : 1) < ($1.start, $1.source == .rounds ? 0 : 1) }
        return sorted.count > limit ? Array(sorted.suffix(limit)) : sorted
    }

    private struct BucketKey: Hashable {
        var start: Date
        var source: HistoryBucket.Source
    }

    /// The folder and everything in it.
    public func removeAll() {
        for (name, _) in files() {
            unlink(directory + "/" + name)
        }
        rmdir(directory)
    }

    /// Bytes on disk, for the measurements.
    public var size: Int {
        files().reduce(0) { total, file in
            var status = stat()
            return stat(directory + "/" + file.name, &status) == 0 ? total + Int(status.st_size) : total
        }
    }

    // MARK: Files and days

    static func fileName(tier: HistoryTier, day: Int) -> String {
        "\(tier.code)-\(day).tsv"
    }

    /// The UTC day of `date` as yyyymmdd.
    public static func day(of date: Date) -> Int {
        let days = Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
        // Days to a civil date (Howard Hinnant's algorithm).
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return year * 10_000 + month * 100 + day
    }

    /// The history files in the folder, with their days.
    func files(of tier: HistoryTier? = nil) -> [(name: String, day: Int)] {
        guard let folder = opendir(directory) else { return [] }
        defer { closedir(folder) }
        var result: [(String, Int)] = []
        while let entry = readdir(folder) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard name.hasSuffix(".tsv"), let dash = name.lastIndex(of: "-") else { continue }
            let code = String(name[..<dash])
            guard let day = Int(name[name.index(after: dash)...].dropLast(4)), let fileTier = HistoryTier.allCases.first(where: { $0.code == code }) else { continue }
            if let tier, fileTier != tier { continue }
            result.append((name, day))
        }
        return result.sorted { $0.0 < $1.0 }
    }

    private func removeFiles(of tier: HistoryTier, before day: Int) {
        for (name, fileDay) in files(of: tier) where fileDay < day {
            unlink(directory + "/" + name)
        }
    }

    private func makeDirectory() throws(WriteError) {
        var status = stat()
        if stat(directory, &status) == 0 { return }
        let parent = FleetSystem.directory(of: directory)
        if parent != directory, parent != "/", parent != "." {
            try HistoryFiles(directory: parent).makeDirectory()
        }
        if mkdir(directory, 0o700) != 0, errno != EEXIST { throw .directory(errno) }
    }
}
