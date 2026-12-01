/// Where a session's rounds come from: `LinuxSampler` on a Linux server,
/// This Mac's sampler on a Mac.
public protocol AgentRoundSource: AnyObject {
    /// One round; nil when the host's statistics could not be read.
    func round(_ request: AgentRequest) async -> AgentRound?
}

extension LinuxSampler: AgentRoundSource {}

/// Answers request lines with reply lines. Every line is checked before
/// anything is read for it; a line that is not exactly a request gets an
/// error reply and changes nothing. A `fleet` line goes to `fleet` and gets
/// no reply unless it is refused; a `history` line to `history`.
public final class AgentSession {
    public typealias History = @Sendable (AgentHistoryRequest) async -> AgentHistory

    private let source: any AgentRoundSource
    private let fleet: AgentFleet?
    private let history: History?

    public init(source: any AgentRoundSource, fleet: AgentFleet? = nil, history: History? = nil) {
        self.source = source
        self.fleet = fleet
        self.history = history
    }

    /// The reply line (without its newline) to one request line; nil for a
    /// `fleet` line that was taken.
    public func reply(to line: some Collection<UInt8>) async -> String? {
        if line.starts(with: FleetLine.prefix.utf8) {
            guard let fleet else { return AgentLines.encode(AgentReply(id: nil, error: "this stream takes no fleet line")) }
            return fleet.receive(line.dropFirst(FleetLine.prefix.utf8.count)).map { AgentLines.encode(AgentReply(id: nil, error: $0)) }
        }
        if line.starts(with: (AgentHistoryRequest.keyword + " ").utf8) {
            let request: AgentHistoryRequest
            do {
                request = try AgentHistoryRequest.parse(line)
            } catch {
                return AgentLines.encode(AgentReply(id: nil, error: error.message))
            }
            guard let history else { return AgentLines.encode(AgentReply(id: request.id, error: "this agent keeps no history")) }
            return AgentLines.encode(AgentReply(id: request.id, history: await history(request)))
        }
        let request: AgentRequest
        do {
            request = try AgentRequest.parse(line)
        } catch {
            return AgentLines.encode(AgentReply(id: nil, error: error.message))
        }
        guard let round = await source.round(request) else {
            return AgentLines.encode(AgentReply(id: request.id, error: "could not read the host's statistics"))
        }
        return AgentLines.encode(AgentReply(id: request.id, round: round))
    }

    /// The reply to a line `LineSplitter` refused.
    public static func refusal(_ error: AgentProtocolError) -> String {
        AgentLines.encode(AgentReply(id: nil, error: error.message))
    }
}

/// Cuts the agent's input into lines. A request longer than the protocol
/// allows (a `fleet` line longer than `FleetLine.maximumLength`) is
/// refused once and dropped up to its newline; input that ends without a
/// newline is no request.
public struct LineSplitter {
    private var pending: [UInt8] = []
    private var discarding = false
    private static let fleetPrefix = Array(FleetLine.prefix.utf8)
    private static let fleetLimit = FleetLine.prefix.utf8.count + FleetLine.maximumLength

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [Result<[UInt8], AgentProtocolError>] {
        var lines: [Result<[UInt8], AgentProtocolError>] = []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if discarding {
                    discarding = false
                } else {
                    lines.append(.success(pending))
                }
                pending.removeAll(keepingCapacity: true)
            } else if !discarding {
                pending.append(byte)
                if pending.count > AgentProtocol.maximumRequestLength {
                    let fleet = pending.starts(with: Self.fleetPrefix)
                    if !fleet || pending.count > Self.fleetLimit {
                        lines.append(.failure(.tooLong))
                        pending.removeAll(keepingCapacity: true)
                        discarding = true
                    }
                }
            }
        }
        return lines
    }
}
