import FleetBarAgentKit
import Foundation

// This Mac's way out. FleetBar reads This Mac in its own process, so its
// rounds never fail; what fails is the Mac's connection (Wi-Fi gone, the
// line down). Two things tell it without any traffic of their own: the
// network path macOS reports (NWPathMonitor, watched by the app, which wakes
// only when the path changes) and the rounds FleetBar runs to the servers
// anyway. Nothing personal is kept: no network name, address or interface
// name, only the kind of interface.

/// The network path as macOS reports it.
public struct PathState: Sendable, Equatable {
    public enum Status: String, Sendable, Codable {
        case satisfied
        case unsatisfied
        /// Usable once a connection is made (a VPN on demand, a modem).
        case requiresConnection
    }

    public enum Interface: String, Sendable, Codable {
        case wifi
        case wiredEthernet
        case cellular
        case other
    }

    public var status: Status
    /// The kind of interface the path goes through; nil without one.
    public var interface: Interface?

    public init(status: Status, interface: Interface?) {
        self.status = status
        self.interface = interface
    }

    public var isSatisfied: Bool {
        status == .satisfied
    }
}

/// One change of the path.
public struct PathChange: Sendable, Equatable {
    public var date: Date
    /// nil for the first path FleetBar learned.
    public var from: PathState?
    public var to: PathState

    public init(date: Date, from: PathState?, to: PathState) {
        self.date = date
        self.from = from
        self.to = to
    }
}

/// The latest path changes, oldest first, as This Mac's detail window lists
/// them: at most `limit`, none older than a day but the current one.
public struct PathLog: Sendable, Equatable {
    public static let limit = 20
    public static let keep: TimeInterval = 86_400

    public private(set) var changes: [PathChange] = []

    public init() {}

    /// The path now; nil before macOS first reported it.
    public var current: PathState? {
        changes.last?.to
    }

    /// When the path last changed (or FleetBar first learned it).
    public var changedAt: Date? {
        changes.last?.date
    }

    /// Keeps `state` when it differs from the current path; returns the
    /// change.
    @discardableResult
    public mutating func record(_ state: PathState, at date: Date) -> PathChange? {
        guard state != current else { return nil }
        let change = PathChange(date: date, from: current, to: state)
        changes.append(change)
        changes.removeAll { $0 != change && date.timeIntervalSince($0.date) > Self.keep }
        if changes.count > Self.limit {
            changes.removeFirst(changes.count - Self.limit)
        }
        return change
    }
}

/// Whether This Mac got out in a round.
public enum LocalLink {
    /// A server's latest finished round.
    public struct Evidence: Sendable, Equatable {
        public var answered: Bool
        public var finished: Date

        public init(answered: Bool, finished: Date) {
            self.answered = answered
            self.finished = finished
        }
    }

    /// One of This Mac's rounds: true (up) when the path stayed satisfied
    /// since the round before and a server that finished a round since
    /// `since` (the latest resume or path change) answered it; false (down)
    /// when the path was not satisfied at some point, or every such server
    /// failed its round (so when every server is down at once, This Mac
    /// reads as down too); nil (no data) before macOS reported a path, or
    /// while no server has finished a round since `since`. Without servers
    /// the path alone decides.
    public static func verdict(path: PathState?, droppedSinceLastRound: Bool, servers: [Evidence?], since: Date) -> Bool? {
        guard let path else { return nil }
        guard path.isSatisfied, !droppedSinceLastRound else { return false }
        guard !servers.isEmpty else { return true }
        let recent = servers.compactMap(\.self).filter { $0.finished >= since }
        guard !recent.isEmpty else { return nil }
        return recent.contains(where: \.answered)
    }
}
