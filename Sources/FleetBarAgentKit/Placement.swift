#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// What `fleetbar pick` asks of a host. A requirement left nil is not
/// checked.
public struct PlacementRequirements: Codable, Sendable, Equatable {
    /// Free cores: logical CPUs less the 1-minute load.
    public var cores: Double?
    /// Available memory.
    public var memoryBytes: Int64?
    /// Free space on the host's roomiest disk.
    public var diskBytes: Int64?
    /// Only these hosts (by name or ssh destination); empty for all.
    public var only: [String]
    public var exclude: [String]

    public init(cores: Double? = nil, memoryBytes: Int64? = nil, diskBytes: Int64? = nil, only: [String] = [], exclude: [String] = []) {
        self.cores = cores
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.only = only
        self.exclude = exclude
    }
}

/// `fleetbar pick`'s data: the requirements, the best host that fits
/// (null when none does) and every host ranked, with why.
public struct PlacementResult: Codable, Sendable, Equatable {
    public var generatedAt: Date
    public var appRunning: Bool
    public var maxAgeSeconds: Double
    public var requirements: PlacementRequirements
    /// The host to run the work on: the first of `candidates` when it
    /// fits; null when none does.
    public var best: Candidate?
    /// Every host: those that fit, best first, then those that do not,
    /// then those not considered.
    public var candidates: [Candidate]

    public struct Candidate: Codable, Sendable, Equatable {
        public var name: String
        public var ssh: String?
        public var kind: FleetSnapshot.Kind?
        /// Reachable, fresh and listed.
        public var considered: Bool
        public var fits: Bool
        /// 1 for the pick; nil for a host that does not fit.
        public var rank: Int?
        /// Why it was not considered or does not fit.
        public var reasons: [Reason]
        public var headroom: FleetSnapshot.Headroom?
        public var logicalCores: Int?
        public var loadFive: Double?
        /// Free space on the roomiest disk and where it is.
        public var maxDiskFreeBytes: Int64?
        public var maxDiskMount: String?
        public var ageSeconds: Double?
        /// How the host was read; on a server, `self` is the host the
        /// command runs on.
        public var source: FleetSnapshot.Source?
    }

    public enum Reason: String, Codable, Sendable {
        /// Named by `--exclude`.
        case excluded
        /// Not among `--only`.
        case notListed
        case unreachable
        /// No reading, or one older than `maxAgeSeconds`.
        case stale
        /// Fewer free cores than `--cores` (or the count is not known).
        case cores
        /// Less available memory than `--memory`.
        case memory
        /// No disk with `--disk` free.
        case disk
    }

    enum CodingKeys: String, CodingKey {
        case generatedAt, appRunning, maxAgeSeconds, requirements, best, candidates
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(generatedAt, forKey: .generatedAt)
        try container.encode(appRunning, forKey: .appRunning)
        try container.encode(maxAgeSeconds, forKey: .maxAgeSeconds)
        try container.encode(requirements, forKey: .requirements)
        // null rather than absent when no host fits: it is the field an
        // agent reads first.
        try container.encode(best, forKey: .best)
        try container.encode(candidates, forKey: .candidates)
    }
}

public enum Placement {
    /// Ranks the hosts of a snapshot for new work.
    ///
    /// 1. A host is considered when it is listed (`only`, not `exclude`),
    ///    reachable and not stale.
    /// 2. It fits when its free cores (logical CPUs less the 1-minute
    ///    load) reach `cores`, its available memory reaches `memoryBytes`,
    ///    and its roomiest disk has `diskBytes` free.
    /// 3. Those that fit rank by: not busy first, then more free cores,
    ///    then more available memory, then name.
    public static func pick(_ snapshot: FleetSnapshot, _ requirements: PlacementRequirements) -> PlacementResult {
        var fitting: [PlacementResult.Candidate] = []
        var short: [PlacementResult.Candidate] = []
        var unconsidered: [PlacementResult.Candidate] = []
        for host in snapshot.hosts {
            var candidate = PlacementResult.Candidate(
                name: host.name,
                ssh: host.ssh,
                kind: host.kind,
                considered: false,
                fits: false,
                rank: nil,
                reasons: [],
                headroom: host.headroom,
                logicalCores: host.cores?.logical,
                loadFive: host.load?.five,
                maxDiskFreeBytes: nil,
                maxDiskMount: nil,
                ageSeconds: host.ageSeconds,
                source: host.source
            )
            if let roomiest = host.disks?.max(by: { $0.freeBytes < $1.freeBytes }) {
                candidate.maxDiskFreeBytes = roomiest.freeBytes
                candidate.maxDiskMount = roomiest.mount
            }
            if matches(host, requirements.exclude) { candidate.reasons.append(.excluded) }
            if !requirements.only.isEmpty, !matches(host, requirements.only) { candidate.reasons.append(.notListed) }
            if !host.reachable { candidate.reasons.append(.unreachable) }
            if host.stale || host.headroom == nil { candidate.reasons.append(.stale) }
            guard candidate.reasons.isEmpty, let headroom = host.headroom else {
                unconsidered.append(candidate)
                continue
            }
            candidate.considered = true
            if let cores = requirements.cores, (headroom.freeCores ?? -1) < cores {
                candidate.reasons.append(.cores)
            }
            if let memory = requirements.memoryBytes, headroom.availableMemoryBytes < memory {
                candidate.reasons.append(.memory)
            }
            if let disk = requirements.diskBytes, (candidate.maxDiskFreeBytes ?? -1) < disk {
                candidate.reasons.append(.disk)
            }
            candidate.fits = candidate.reasons.isEmpty
            if candidate.fits { fitting.append(candidate) } else { short.append(candidate) }
        }
        fitting.sort(by: better)
        short.sort(by: better)
        for index in fitting.indices {
            fitting[index].rank = index + 1
        }
        return PlacementResult(
            generatedAt: snapshot.generatedAt,
            appRunning: snapshot.appRunning,
            maxAgeSeconds: snapshot.maxAgeSeconds,
            requirements: requirements,
            best: fitting.first,
            candidates: fitting + short + unconsidered
        )
    }

    /// The ranking: not busy first, then more free cores, then more
    /// available memory, then name.
    static func better(_ lhs: PlacementResult.Candidate, _ rhs: PlacementResult.Candidate) -> Bool {
        let left = lhs.headroom
        let right = rhs.headroom
        if (left?.busy ?? true) != (right?.busy ?? true) { return !(left?.busy ?? true) }
        let leftCores = left?.freeCores ?? -1
        let rightCores = right?.freeCores ?? -1
        if leftCores != rightCores { return leftCores > rightCores }
        let leftMemory = left?.availableMemoryBytes ?? -1
        let rightMemory = right?.availableMemoryBytes ?? -1
        if leftMemory != rightMemory { return leftMemory > rightMemory }
        return lhs.name < rhs.name
    }

    /// A host is named by its name or its ssh destination.
    static func matches(_ host: FleetSnapshot.Host, _ names: [String]) -> Bool {
        names.contains { $0 == host.name || ($0 == host.ssh && host.ssh != nil) }
    }

    /// "8G", "512M", "1.5T", "20GB", "8GiB" or a number of bytes; K, M, G
    /// and T are powers of 1024, as df -h counts. nil for anything else.
    public static func parseSize(_ text: String) -> Int64? {
        var number = FleetText.trimmed(text).uppercased()
        for suffix in ["IB", "B"] where number.hasSuffix(suffix) && number.count > suffix.count {
            number.removeLast(suffix.count)
            break
        }
        var scale = 1.0
        if let last = number.last, let power = ["K": 1, "M": 2, "G": 3, "T": 4][String(last)] {
            scale = (0 ..< power).reduce(1.0) { value, _ in value * 1024 }
            number.removeLast()
        }
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let value = Double(number), value.isFinite, value >= 0
        else {
            return nil
        }
        let bytes = value * scale
        guard bytes < Double(Int64.max) else { return nil }
        return Int64(bytes.rounded())
    }
}
