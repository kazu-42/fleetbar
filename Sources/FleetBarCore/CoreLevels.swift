import Foundation

/// The kind of a CPU core as Stats colours it: efficiency, performance and,
/// on the newest Apple chips, super cores.
public enum CoreKind: String, Sendable, Equatable, Codable {
    case efficiency
    case performance
    case `super`
    /// A core without a known kind (Intel, Linux).
    case other
}
