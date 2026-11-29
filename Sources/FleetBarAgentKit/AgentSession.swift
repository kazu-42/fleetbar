/// Where a session's rounds come from: `LinuxSampler` on a Linux server,
/// This Mac's sampler on a Mac.
public protocol AgentRoundSource: AnyObject {
    /// One round; nil when the host's statistics could not be read.
    func round(_ request: AgentRequest) async -> AgentRound?
}

extension LinuxSampler: AgentRoundSource {}

/// Answers request lines with reply lines. Every line is checked before
/// anything is read for it; a line that is not exactly a request gets an
/// error reply and changes nothing.
public final class AgentSession {
    private let source: any AgentRoundSource

    public init(source: any AgentRoundSource) {
        self.source = source
    }

    /// The reply line (without its newline) to one request line.
    public func reply(to line: some Collection<UInt8>) async -> String {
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

/// Cuts the agent's input into lines. A line longer than the protocol
/// allows is refused once and dropped up to its newline; input that ends
/// without a newline is no request.
public struct LineSplitter {
    private var pending: [UInt8] = []
    private var discarding = false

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
                    lines.append(.failure(.tooLong))
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                }
            }
        }
        return lines
    }
}
