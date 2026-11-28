import Foundation

/// The one menu bar icon: a gauge for the busiest reachable host, or a
/// warning when a host keeps failing. A value, so the label redraws only
/// when it actually changes.
public enum MenuBarIcon: Sendable, Equatable {
    case gauge(GaugeLevel)
    case warning

    /// The needle positions SF Symbols draws.
    public enum GaugeLevel: Int, Sendable, CaseIterable {
        case empty = 0
        case third = 33
        case half = 50
        case twoThirds = 67
        case full = 100
    }

    /// The facts about one host the icon depends on.
    public struct HostInput: Sendable, Equatable {
        public var cpuPercent: Double?
        public var consecutiveFailures: Int

        public init(cpuPercent: Double?, consecutiveFailures: Int) {
            self.cpuPercent = cpuPercent
            self.consecutiveFailures = consecutiveFailures
        }
    }

    /// Failures in a row before a host turns the icon into a warning; one
    /// dropped round (a Wi-Fi hiccup, a wake from sleep) does not.
    public static let warningThreshold = 2

    public static func state(for hosts: [HostInput], configurationError: Bool = false) -> MenuBarIcon {
        if configurationError || hosts.contains(where: { $0.consecutiveFailures >= warningThreshold }) {
            return .warning
        }
        // A host whose last round failed has no current reading.
        let busiest = hosts
            .filter { $0.consecutiveFailures == 0 }
            .compactMap(\.cpuPercent)
            .max() ?? 0
        return .gauge(level(forCPU: busiest))
    }

    /// The needle closest to `percent`.
    public static func level(forCPU percent: Double) -> GaugeLevel {
        switch percent {
        case ..<17: .empty
        case ..<42: .third
        case ..<59: .half
        case ..<84: .twoThirds
        default: .full
        }
    }

    public var symbolName: String {
        switch self {
        case let .gauge(level): "gauge.with.dots.needle.\(level.rawValue)percent"
        case .warning: "exclamationmark.triangle"
        }
    }
}
