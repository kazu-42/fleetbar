import Foundation

/// The kind of a CPU core as Stats colours it: efficiency, performance and,
/// on the newest Apple chips, super cores.
public enum CoreKind: String, Sendable, Equatable, Codable {
    case efficiency
    case performance
    case `super`
    /// A core without a known kind (Intel, Linux).
    case other

    /// The kind macOS names a performance level by (`hw.perflevelN.name`):
    /// "Efficiency", "Performance" and, on M5 Pro and Max, "Super".
    public init(levelName: String) {
        switch levelName.trimmingCharacters(in: .whitespaces).lowercased() {
        case "efficiency": self = .efficiency
        case "performance": self = .performance
        case "super": self = .super
        default: self = .other
        }
    }
}

/// One performance level of an Apple silicon CPU (`hw.perflevelN`).
public struct CoreLevel: Sendable, Equatable {
    public var name: String
    public var kind: CoreKind
    public var logicalCores: Int

    public init(name: String, logicalCores: Int) {
        self.name = name
        kind = CoreKind(levelName: name)
        self.logicalCores = logicalCores
    }
}

/// The performance levels of a Mac's CPU and the kind of each logical CPU.
/// This Mac reads them with sysctlbyname, a Mac over SSH with
/// `sysctl hw.perflevel0 hw.perflevel1 hw.perflevel2`; Linux has none.
public enum CoreLevels {
    /// The levels in sysctl's numbering (0 is the fastest) from lines like
    /// `hw.perflevel0.name: Super` and `hw.perflevel0.logicalcpu: 6`. A
    /// level without a name or without cores is left out, and so is a CPU
    /// with a single level (an Intel Mac): there is nothing to tell apart.
    public static func parse(_ text: String) -> [CoreLevel] {
        var names: [Int: String] = [:]
        var counts: [Int: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let parts = key.split(separator: ".")
            guard parts.count == 3, parts[0] == "hw", parts[1].hasPrefix("perflevel"),
                  let level = Int(parts[1].dropFirst("perflevel".count))
            else {
                continue
            }
            switch parts[2] {
            case "name": names[level] = value
            case "logicalcpu": counts[level] = Int(value)
            default: break
            }
        }
        return levels(names: names, counts: counts)
    }

    /// Levels from their names and logical CPU counts by number.
    public static func levels(names: [Int: String], counts: [Int: Int]) -> [CoreLevel] {
        let levels = names.keys.sorted().compactMap { level -> CoreLevel? in
            guard let name = names[level], !name.isEmpty, let count = counts[level], count > 0 else { return nil }
            return CoreLevel(name: name, logicalCores: count)
        }
        return levels.count > 1 ? levels : []
    }

    /// The kind of each logical CPU in the kernel's numbering, which
    /// host_processor_info and Linux's /proc/stat follow: the slowest
    /// level's cores come first, the fastest last. On an M5 Pro cpu0-11
    /// are its Performance cores and cpu12-17 its Super cores; on M1 to M4
    /// the efficiency cores are cpu0 onwards.
    public static func kinds(_ levels: [CoreLevel]) -> [CoreKind] {
        levels.reversed().flatMap { Array(repeating: $0.kind, count: $0.logicalCores) }
    }

    /// The mean use of the cores of `kind`, in percent; nil when the kinds
    /// do not match the per-core values or no core is of that kind.
    public static func usage(of kind: CoreKind, coreUsage: [Double], kinds: [CoreKind]) -> Double? {
        guard kinds.count == coreUsage.count else { return nil }
        let values = zip(kinds, coreUsage).filter { $0.0 == kind }.map(\.1)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}
