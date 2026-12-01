// The line protocol between FleetBar and fleetbar-agent, the reader FleetBar
// starts on a server over its own SSH connection:
//
//     ssh <alias> '/bin/sh -c '\''exec "$HOME/.local/bin/fleetbar-agent" stream'\'''
//
// The agent prints one hello line, then answers each request line FleetBar
// writes with one reply line, and exits at the end of its input, so it lives
// exactly as long as the channel. Since protocol 2 FleetBar also writes the
// fleet's snapshot before a round (`fleet {…}`, see FleetLine), which gets
// no reply unless it is refused, and the agent may write an event line of
// its own (`{"event":"refresh",…}`) when fleetbar on its host asks for one. It has no timer of its own: FleetBar asks
// for every round, and its pacing (the open and closed intervals, Low Power
// Mode, the back-off of a host that does not answer, a Mac asleep) stays the
// only one. A request is a fixed line of a few tokens; the agent runs no
// command or shell text it is sent and refuses any line that is not exactly
// a request.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public enum AgentProtocol {
    /// The agent's version. FleetBar installs its own copy of the agent on a
    /// host whose agent reports another one, so the two always match.
    public static let version = "1.2.0"
    /// Changes with the meaning of a line, so a FleetBar and an agent that
    /// do not share it never read each other's.
    public static let protocolVersion = 2
    /// The longest request line read, newline excluded.
    public static let maximumRequestLength = 128
    /// The agent's file, relative to the home directory.
    public static let installPath = ".local/bin/fleetbar-agent"
    /// The name the hello line carries.
    public static let agentName = "fleetbar-agent"
}

/// Why a request line was refused.
public enum AgentProtocolError: Error, Equatable, Sendable {
    case tooLong
    case notASCII
    case malformed(String)

    public var message: String {
        switch self {
        case .tooLong: "request longer than \(AgentProtocol.maximumRequestLength) bytes"
        case .notASCII: "request is not printable ASCII"
        case let .malformed(reason): reason
        }
    }
}

/// One round FleetBar asks for:
///
///     round <id> detail=<0|1> probes=<name,…>|-
///
/// `id` is echoed in the reply, so a reply that comes too late for its
/// round is never taken for the next one's. Every round reads the CPU,
/// memory, network, load and the disks' space; the probes add what an open
/// view shows.
public struct AgentRequest: Sendable, Equatable {
    public enum Probe: String, CaseIterable, Sendable, Comparable {
        /// The busiest processes (by CPU, and by memory in a detail round).
        case processes = "procs"
        /// The disks' read and write rates.
        case disk
        /// The GPUs.
        case gpu
        /// Temperature sensors that read without root.
        case sensors
        /// The disk reads and writes of this user's own processes.
        case processIO = "procio"

        public static func < (lhs: Probe, rhs: Probe) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }

    /// The largest id: nine digits.
    public static let maximumID = 999_999_999

    public var id: Int
    /// A detail window is on screen: longer process lists, by memory too.
    public var detail: Bool
    public var probes: Set<Probe>

    public init(id: Int, detail: Bool, probes: Set<Probe>) {
        self.id = id
        self.detail = detail
        self.probes = probes
    }

    /// The request as FleetBar writes it, without the newline.
    public var line: String {
        let names = probes.sorted().map(\.rawValue)
        return "round \(id) detail=\(detail ? 1 : 0) probes=\(names.isEmpty ? "-" : names.joined(separator: ","))"
    }

    /// Reads one request line (without its newline). Only the exact form
    /// `line` writes is accepted: four tokens split by single spaces, in
    /// this order, an id of one to nine digits without a leading zero, a
    /// detail flag of 0 or 1, and either `-` or known probe names, each at
    /// most once, split by commas.
    public static func parse(_ bytes: some Collection<UInt8>) throws(AgentProtocolError) -> AgentRequest {
        guard bytes.count <= AgentProtocol.maximumRequestLength else { throw .tooLong }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { throw .notASCII }
        let text = String(decoding: bytes, as: UTF8.self)
        let tokens = text.split(separator: " ", omittingEmptySubsequences: false)
        guard tokens.count == 4 else { throw .malformed("expected 4 tokens, got \(tokens.count)") }
        guard tokens[0] == "round" else { throw .malformed("unknown request") }

        let idToken = tokens[1]
        guard (1 ... 9).contains(idToken.count), idToken.allSatisfy({ $0.isASCII && $0.isNumber }),
              idToken == "0" || !idToken.hasPrefix("0"), let id = Int(idToken)
        else {
            throw .malformed("bad id")
        }

        let detail: Bool
        switch tokens[2] {
        case "detail=0": detail = false
        case "detail=1": detail = true
        default: throw .malformed("bad detail flag")
        }

        guard tokens[3].hasPrefix("probes=") else { throw .malformed("bad probes") }
        let list = tokens[3].dropFirst("probes=".count)
        var probes: Set<Probe> = []
        if list != "-" {
            for name in list.split(separator: ",", omittingEmptySubsequences: false) {
                guard let probe = Probe(rawValue: String(name)) else { throw .malformed("unknown probe") }
                guard probes.insert(probe).inserted else { throw .malformed("probe listed twice") }
            }
        }
        return AgentRequest(id: id, detail: detail, probes: probes)
    }
}

/// The agent's first line: who it is, so FleetBar can tell whether the
/// installed agent is the one it ships.
public struct AgentHello: Codable, Sendable, Equatable {
    public var agent: String
    public var version: String
    public var `protocol`: Int
    /// `uname -s` and `uname -m`.
    public var kernel: String
    public var arch: String

    public init(agent: String = AgentProtocol.agentName, version: String = AgentProtocol.version, protocol: Int = AgentProtocol.protocolVersion, kernel: String, arch: String) {
        self.agent = agent
        self.version = version
        self.protocol = `protocol`
        self.kernel = kernel
        self.arch = arch
    }

    /// Whether this is the agent FleetBar ships.
    public var isCurrent: Bool {
        agent == AgentProtocol.agentName && version == AgentProtocol.version && self.protocol == AgentProtocol.protocolVersion
    }
}

/// The answer to one request: its round or history, or why there is none.
public struct AgentReply: Codable, Sendable, Equatable {
    /// The request's id; nil when the request could not be read at all.
    public var id: Int?
    public var round: AgentRound?
    public var history: AgentHistory?
    public var error: String?

    public init(id: Int?, round: AgentRound? = nil, history: AgentHistory? = nil, error: String? = nil) {
        self.id = id
        self.round = round
        self.history = history
        self.error = error
    }
}

/// Writes the agent's lines: compact JSON, one line each.
public enum AgentLines {
    public static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else {
            return #"{"error":"could not encode the reply"}"#
        }
        // JSON escapes every control character, so the line holds no newline.
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from line: some StringProtocol) throws -> Value {
        try JSONDecoder().decode(type, from: Data(line.utf8))
    }
}
