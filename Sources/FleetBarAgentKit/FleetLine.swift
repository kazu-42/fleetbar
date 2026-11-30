#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// What FleetBar and a server's agent say to each other about the fleet, on
// the channel FleetBar already keeps open (this Mac → ssh → `fleetbar-agent
// stream`), so fleetbar on the server answers for every host without the
// server reaching the Mac:
//
//     FleetBar → agent    fleet {"v":1,"you":"Build VM",…}    with each round
//     agent → FleetBar    {"event":"refresh","id":3,…}        when fleetbar
//                                                             there asks for
//                                                             --refresh
//
// A `fleet` line gets no reply unless the agent refuses it (one error line,
// without an id), so a round still costs one request and one reply. Only
// what placement needs travels: no process list, no address, no ssh
// destination. Both lines are bounded and versioned and read strictly.

/// The fleet's snapshot as FleetBar sends it to one server's agent.
public struct FleetLine: Codable, Sendable, Equatable {
    public static let version = 1
    /// The line starts with this.
    public static let prefix = "fleet "
    /// The longest payload, prefix and newline excluded.
    public static let maximumLength = 65_536
    public static let maximumHosts = 64
    public static let maximumDisks = 16
    static let maximumName = 256
    static let maximumMount = 1024

    public var v: Int
    /// When FleetBar made the line, on the Mac's clock; the hosts' ages
    /// are taken against it, never against the server's clock.
    public var generatedAt: Date
    /// The receiving host's name in FleetBar.
    public var you: String
    /// FleetBar's version on the Mac.
    public var appVersion: String
    /// How often FleetBar reads this host now (and sends the line): the
    /// popover's open or closed interval.
    public var intervalSeconds: Double
    /// The id of the latest `refresh` event this line answers.
    public var refreshed: Int?
    public var hosts: [Host]

    public init(generatedAt: Date, you: String, appVersion: String = FleetBarVersion.current, intervalSeconds: Double, refreshed: Int? = nil, hosts: [Host]) {
        v = Self.version
        self.generatedAt = generatedAt
        self.you = you
        self.appVersion = appVersion
        self.intervalSeconds = intervalSeconds
        self.refreshed = refreshed
        self.hosts = hosts
    }

    /// One host as placement needs it.
    public struct Host: Codable, Sendable, Equatable {
        public var name: String
        /// `linux` or `macos` (the Mac FleetBar runs on is `macos` here);
        /// nil before the host first answered.
        public var kind: FleetSnapshot.Kind?
        public var reachable: Bool
        public var sampledAt: Date?
        public var cpu: FleetSnapshot.CPU?
        public var cores: FleetSnapshot.Cores?
        public var load: FleetSnapshot.Load?
        public var memory: Memory?
        public var disks: [FleetSnapshot.Disk]?
        public var network: FleetSnapshot.Network?
        public var headroom: FleetSnapshot.Headroom?

        public init(name: String, kind: FleetSnapshot.Kind?, reachable: Bool, sampledAt: Date?, cpu: FleetSnapshot.CPU? = nil, cores: FleetSnapshot.Cores? = nil, load: FleetSnapshot.Load? = nil, memory: Memory? = nil, disks: [FleetSnapshot.Disk]? = nil, network: FleetSnapshot.Network? = nil, headroom: FleetSnapshot.Headroom? = nil) {
            self.name = name
            self.kind = kind
            self.reachable = reachable
            self.sampledAt = sampledAt
            self.cpu = cpu
            self.cores = cores
            self.load = load
            self.memory = memory
            self.disks = disks
            self.network = network
            self.headroom = headroom
        }

        /// A snapshot's entry, cut to what travels.
        public init(_ host: FleetSnapshot.Host) {
            self.init(
                name: host.name,
                kind: host.kind == .local ? .macos : host.kind,
                reachable: host.reachable,
                sampledAt: host.sampledAt,
                cpu: host.cpu,
                cores: host.cores,
                load: host.load,
                memory: host.memory.map { Memory(totalBytes: $0.totalBytes, availableBytes: $0.availableBytes, swapUsedBytes: $0.swapUsedBytes, swapTotalBytes: $0.swapTotalBytes, pressure: $0.pressure) },
                disks: host.disks.map { Array($0.prefix(FleetLine.maximumDisks)) },
                network: host.network,
                headroom: host.headroom
            )
        }
    }

    public struct Memory: Codable, Sendable, Equatable {
        public var totalBytes: Int64
        public var availableBytes: Int64
        public var swapUsedBytes: Int64
        public var swapTotalBytes: Int64
        public var pressure: String?

        public init(totalBytes: Int64, availableBytes: Int64, swapUsedBytes: Int64, swapTotalBytes: Int64, pressure: String? = nil) {
            self.totalBytes = totalBytes
            self.availableBytes = availableBytes
            self.swapUsedBytes = swapUsedBytes
            self.swapTotalBytes = swapTotalBytes
            self.pressure = pressure
        }
    }

    /// The line FleetBar writes, without its newline; nil when it would be
    /// longer than an agent reads.
    public var text: String? {
        guard let data = try? FleetSnapshot.encoder(pretty: false).encode(self), data.count <= Self.maximumLength else { return nil }
        return Self.prefix + String(decoding: data, as: UTF8.self)
    }

    public enum ParseError: Error, Equatable, Sendable {
        case tooLong
        case malformed
        case unsupportedVersion(Int)
        case invalid(String)

        public var message: String {
            switch self {
            case .tooLong: "fleet line longer than \(FleetLine.maximumLength) bytes"
            case .malformed: "fleet line is not a fleet snapshot in JSON"
            case let .unsupportedVersion(version): "fleet line version \(version) is not \(FleetLine.version)"
            case let .invalid(reason): "fleet line: \(reason)"
            }
        }
    }

    /// Reads a line's payload (what follows "fleet "), and checks every
    /// bound.
    public static func parse(_ payload: some Collection<UInt8>) throws(ParseError) -> FleetLine {
        guard payload.count <= maximumLength else { throw .tooLong }
        let line: FleetLine
        do {
            line = try FleetSnapshot.decoder.decode(FleetLine.self, from: Data(payload))
        } catch {
            // A version this agent cannot read says so, whatever else it holds.
            if let version = try? JSONDecoder().decode(Version.self, from: Data(payload)), version.v != Self.version {
                throw .unsupportedVersion(version.v)
            }
            throw .malformed
        }
        guard line.v == version else { throw .unsupportedVersion(line.v) }
        guard !line.you.isEmpty, line.you.count <= maximumName else { throw .invalid("bad receiving host name") }
        guard line.intervalSeconds.isFinite, line.intervalSeconds > 0, line.intervalSeconds <= 86_400 else { throw .invalid("bad interval") }
        guard line.hosts.count <= maximumHosts else { throw .invalid("more than \(maximumHosts) hosts") }
        var names = Set<String>()
        for host in line.hosts {
            guard !host.name.isEmpty, host.name.count <= maximumName, names.insert(host.name).inserted else { throw .invalid("bad or repeated host name") }
            guard (host.disks?.count ?? 0) <= maximumDisks, host.disks?.allSatisfy({ !$0.mount.isEmpty && $0.mount.count <= maximumMount }) ?? true else {
                throw .invalid("bad disks")
            }
            if let kind = host.kind, kind == .local { throw .invalid("a host's kind cannot be local here") }
        }
        return line
    }

    private struct Version: Decodable {
        var v: Int
    }
}

/// What an agent writes to FleetBar unasked: fleetbar on its host wants
/// the hosts read now.
public struct AgentEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case refresh
    }

    public static let maximumLength = 4096

    public var event: Kind
    /// Counts up within one stream; the `fleet` line that answers carries it.
    public var id: Int
    /// The hosts to read now (names in FleetBar); nil for every host.
    public var hosts: [String]?

    public init(event: Kind = .refresh, id: Int, hosts: [String]? = nil) {
        self.event = event
        self.id = id
        self.hosts = hosts
    }

    /// Whether a line from an agent is an event rather than a reply.
    public static func isEvent(_ line: some StringProtocol) -> Bool {
        line.hasPrefix(#"{"event":"#)
    }

    /// Reads an event line strictly; nil for anything else.
    public static func parse(_ line: some StringProtocol) -> AgentEvent? {
        guard line.utf8.count <= maximumLength, let event = try? JSONDecoder().decode(AgentEvent.self, from: Data(line.utf8)) else { return nil }
        guard event.id >= 0, event.id <= AgentRequest.maximumID else { return nil }
        if let hosts = event.hosts {
            guard hosts.count <= FleetLine.maximumHosts, hosts.allSatisfy({ !$0.isEmpty && $0.count <= FleetLine.maximumName }) else { return nil }
        }
        return event
    }
}

/// What the agent's socket on a server answers fleetbar there.
public struct ServerFleetState: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    /// The Mac's latest line; nil before the first.
    public var line: FleetLine?
    /// Seconds since it arrived, on this host's monotonic clock.
    public var receivedSecondsAgo: Double?
    /// For a refresh: whether the Mac's answer came in time.
    public var refreshed: Bool?

    public init(line: FleetLine?, receivedSecondsAgo: Double?, refreshed: Bool? = nil) {
        schemaVersion = FleetSnapshot.schemaVersion
        self.line = line
        self.receivedSecondsAgo = receivedSecondsAgo
        self.refreshed = refreshed
    }

    /// How long the Mac may stay silent before it counts as gone: three of
    /// its rounds and a margin, so a slow round or Low Power Mode's longer
    /// interval does not count.
    public static func silenceLimit(interval: Double) -> Double {
        3 * interval + 15
    }

    /// The Mac's line is recent enough that the Mac counts as connected.
    public var macIsReporting: Bool {
        guard let line, let ago = receivedSecondsAgo else { return false }
        return ago <= Self.silenceLimit(interval: line.intervalSeconds)
    }

    /// How old a host's reading in the line is now: its age when the Mac
    /// made the line, on the Mac's clock, plus the time since the line
    /// arrived, on this host's.
    public func age(of host: FleetLine.Host) -> Double? {
        guard let line, let sampledAt = host.sampledAt else { return nil }
        return max(0, line.generatedAt.timeIntervalSince(sampledAt)) + (receivedSecondsAgo ?? 0)
    }
}
