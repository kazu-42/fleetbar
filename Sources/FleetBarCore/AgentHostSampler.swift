import CryptoKit
import FleetBarAgentKit
import Foundation
import os

/// Where a server's agent stands, as the settings and the detail window
/// show it.
public enum AgentStatus: Sendable, Equatable {
    /// Not tried yet.
    case checking
    /// Rounds come from the agent.
    case inUse(version: String)
    case installing
    /// Not tried again until the next attempt; MachineStatus reads the host.
    case failed(String)
    /// No agent for this kind of host (or none in this build).
    case unsupported(String)
    /// The owner turned the agents off.
    case off

    public var isInUse: Bool {
        if case .inUse = self { return true }
        return false
    }

    /// The snapshot's name for the state (`fleetbar hosts`, `doctor`).
    public var snapshot: FleetSnapshot.Agent {
        switch self {
        case .checking: FleetSnapshot.Agent(state: "checking")
        case let .inUse(version): FleetSnapshot.Agent(state: "inUse", version: version)
        case .installing: FleetSnapshot.Agent(state: "installing")
        case .failed: FleetSnapshot.Agent(state: "failed")
        case .unsupported: FleetSnapshot.Agent(state: "unsupported")
        case .off: FleetSnapshot.Agent(state: "off")
        }
    }

    /// How `--bench` names the path a server was read by.
    public var benchLabel: String {
        switch self {
        case let .inUse(version): "agent \(version)"
        case .off: "MachineStatus"
        case .checking: "MachineStatus (agent not tried)"
        case .installing: "MachineStatus (agent installing)"
        case let .failed(reason): "MachineStatus (agent failed: \(reason))"
        case let .unsupported(reason): "MachineStatus (no agent: \(reason))"
        }
    }

    /// One line for the settings and the detail window.
    public var summary: String {
        switch self {
        case .checking: "確認中"
        case let .inUse(version): "使用中（fleetbar-agent \(version)）"
        case .installing: "インストール中"
        case let .failed(reason): "失敗: \(reason)"
        case let .unsupported(reason): "未対応: \(reason)"
        case .off: "オフ"
        }
    }
}

/// The agents this build of FleetBar carries, one file per platform in its
/// bundle's Resources/agents (`fleetbar-agent-linux-x86_64`,
/// `fleetbar-agent-darwin-arm64`, …).
public final class AgentBundle: Sendable {
    public let directory: URL?
    private let checksums = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    public init(directory: URL?) {
        self.directory = directory
    }

    /// The app's agents: in the bundle, or next to a bare binary (a build
    /// run from .build, where scripts/build-agents.sh puts them).
    public static func app() -> AgentBundle {
        let candidates = [
            Bundle.main.resourceURL?.appending(path: "agents", directoryHint: .isDirectory),
            Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "agents", directoryHint: .isDirectory),
        ]
        let directory = candidates.compactMap(\.self).first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        return AgentBundle(directory: directory)
    }

    /// The agent's file name for what `uname -sm` printed on a host; nil
    /// for a platform no agent is built for.
    public static func fileName(forUname output: String) -> String? {
        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2 else { return nil }
        let arch = switch fields[1] {
        case "x86_64", "amd64": "x86_64"
        case "aarch64", "arm64": fields[0] == "Darwin" ? "arm64" : "aarch64"
        default: ""
        }
        guard !arch.isEmpty else { return nil }
        switch fields[0] {
        case "Linux": return "fleetbar-agent-linux-\(arch)"
        case "Darwin": return "fleetbar-agent-darwin-\(arch)"
        default: return nil
        }
    }

    /// The agent for a host and its SHA-256, or nil when this build has
    /// none for it.
    public func binary(forUname output: String) -> (url: URL, sha256: String)? {
        guard let directory, let name = Self.fileName(forUname: output) else { return nil }
        let url = directory.appending(path: name)
        if let known = checksums.withLock({ $0[name] }) { return (url, known) }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        checksums.withLock { $0[name] = digest }
        return (url, digest)
    }
}

/// Puts this build's agent on a host: into ~/.local/bin/fleetbar-agent and
/// nowhere else, through the host's own ssh connection. The file arrives
/// under a temporary name, is checked against the build's SHA-256 and only
/// then replaces the old one, so a cut connection or a corrupt copy never
/// leaves a broken agent behind.
public enum AgentInstaller {
    public enum Outcome: Sendable, Equatable {
        case installed
        case unsupported(String)
        case failed(String)
    }

    static let unameScript = "uname -sm"
    static let uploadScript = #"umask 077; mkdir -p "$HOME/.local/bin" && cat > "$HOME/.local/bin/.fleetbar-agent.partial""#
    static let checksumScript = #"f="$HOME/.local/bin/.fleetbar-agent.partial"; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi"#
    static let activateScript = #"cd "$HOME/.local/bin" && chmod 755 .fleetbar-agent.partial && mv -f .fleetbar-agent.partial fleetbar-agent"#
    static let cleanupScript = #"rm -f "$HOME/.local/bin/.fleetbar-agent.partial""#
    /// The installed agent's SHA-256: an agent that reports this build's
    /// version may still be another build of it.
    static let installedChecksumScript = #"f="$HOME/.local/bin/fleetbar-agent"; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi"#

    /// The first word of sha256sum's or shasum's line.
    static func digest(_ result: ProcessResult) -> String? {
        guard result.status == 0 else { return nil }
        return result.output.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
    }

    public static func install(on remote: any AgentRemote, from bundle: AgentBundle) async -> Outcome {
        let uname = await remote.run(unameScript, input: nil)
        let platform = uname.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard uname.status == 0, !platform.isEmpty else {
            return .failed("ホストの種類を読めません")
        }
        guard AgentBundle.fileName(forUname: platform) != nil else {
            return .unsupported(platform)
        }
        guard let binary = bundle.binary(forUname: platform) else {
            return .unsupported("このビルドに \(platform) 用のエージェントがありません")
        }
        let upload = await remote.run(uploadScript, input: binary.url)
        guard upload.status == 0 else {
            _ = await remote.run(cleanupScript, input: nil)
            return .failed("転送できません" + detail(upload))
        }
        let checksum = await remote.run(checksumScript, input: nil)
        guard digest(checksum) == binary.sha256 else {
            _ = await remote.run(cleanupScript, input: nil)
            return .failed(checksum.status == 0 ? "チェックサムが一致しません" : "チェックサムを計算できません" + detail(checksum))
        }
        let activate = await remote.run(activateScript, input: nil)
        guard activate.status == 0 else {
            _ = await remote.run(cleanupScript, input: nil)
            return .failed("配置できません" + detail(activate))
        }
        return .installed
    }

    /// ": <first line of standard error>", or nothing.
    static func detail(_ result: ProcessResult) -> String {
        let line = result.errorOutput.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard !line.isEmpty else { return result.status == nil ? "（時間切れ）" : "" }
        return ": " + String(line.prefix(120))
    }
}

/// A server read by its agent while the agent works, and by MachineStatus
/// (`RemoteHostSampler`) whenever it does not. On the first round, and
/// again after a failure has waited out its delay, it starts
/// `fleetbar-agent stream` over the host's ssh connection, checks the
/// agent's version and installs this build's copy when the host has none or
/// another one. The stream then stays open across rounds and the popover's
/// opening and closing: each round writes one request line and reads one
/// reply line, so no process starts on either side. A host that does not
/// answer at all fails its round as before, without a second try through
/// MachineStatus.
public final class AgentHostSampler: HostSampler {
    /// A round's reply comes within this many seconds or the stream is
    /// dropped.
    static let replyTimeout: Double = 10
    /// The agent's hello comes within this many seconds of starting ssh,
    /// which may first have to connect.
    static let helloTimeout: Double = 15
    /// After a failure the agent is tried again after this many seconds,
    /// doubling up to `retryCap`.
    static let retryDelay: Double = 120
    static let retryCap: Double = 3600

    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "agent")

    private let remote: any AgentRemote
    private let bundle: AgentBundle
    private let fallback: any HostSampler
    private let clock: @Sendable () -> Double
    private let enabled: Bool
    private var channel: (any AgentChannel)?
    private var nextID = 1
    private var retryAt: Double = 0
    private var failures = 0
    public private(set) var status: AgentStatus

    public init(
        remote: any AgentRemote,
        bundle: AgentBundle,
        fallback: any HostSampler,
        enabled: Bool = true,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.remote = remote
        self.bundle = bundle
        self.fallback = fallback
        self.enabled = enabled
        self.clock = clock
        status = enabled ? .checking : .off
    }

    public var agentStatus: AgentStatus? { status }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        guard enabled else { return await fallback.sample(request) }
        if channel == nil, clock() >= retryAt {
            switch await connect() {
            case let .connected(channel, version):
                self.channel = channel
                status = .inUse(version: version)
                failures = 0
            case .unreachable:
                return .empty
            case let .unavailable(status, retry):
                giveUp(status, retryAfter: retry)
            }
        }
        if let channel {
            switch await exchange(request, on: channel) {
            case let .round(round):
                return round.baseline ? .baseline : .reading(HostReading(agent: round, date: Date()))
            case .unreachable:
                self.channel = nil
                _ = await channel.close()
                return .empty
            case let .failed(reason):
                self.channel = nil
                let end = await channel.close()
                Self.logger.error("Agent failed: \(reason, privacy: .public); exit \(end.status.map(String.init) ?? "-", privacy: .public)")
                giveUp(.failed(reason), retryAfter: nil)
            }
        }
        return await fallback.sample(request)
    }

    public func shutdown() async {
        if let channel {
            self.channel = nil
            _ = await channel.close()
        }
        await fallback.shutdown()
    }

    private func giveUp(_ status: AgentStatus, retryAfter: Double?) {
        self.status = status
        failures += 1
        let delay = retryAfter ?? min(Self.retryDelay * pow(2, Double(failures - 1)), Self.retryCap)
        retryAt = clock() + delay
    }

    // MARK: - Connecting

    private enum Connection {
        case connected(any AgentChannel, version: String)
        /// ssh could not reach the host at all.
        case unreachable
        /// The host answers but its agent cannot be used; retry after the
        /// delay (nil: the doubling one, infinity: never).
        case unavailable(AgentStatus, retryAfter: Double?)
    }

    private func connect() async -> Connection {
        var installed = false
        while true {
            guard let channel = remote.startStream() else {
                return .unavailable(.failed("ssh を起動できません"), retryAfter: nil)
            }
            let line = await channel.readLine(timeout: Self.helloTimeout)
            var needsInstall = false
            switch line {
            case let .line(text):
                guard let hello = try? AgentLines.decode(AgentHello.self, from: text), hello.agent == AgentProtocol.agentName else {
                    _ = await channel.close()
                    return .unavailable(.failed("エージェントの応答を読めません"), retryAfter: nil)
                }
                if hello.isCurrent {
                    guard !installed, await isAnotherBuild(hello) else {
                        return .connected(channel, version: hello.version)
                    }
                    Self.logger.notice("Agent \(hello.version, privacy: .public) is another build; installing")
                    _ = await channel.close()
                } else {
                    _ = await channel.close()
                    guard !installed else {
                        return .unavailable(.failed("インストール後も版が \(hello.version) のままです"), retryAfter: Self.retryCap)
                    }
                    Self.logger.notice("Agent \(hello.version, privacy: .public) is not \(AgentProtocol.version, privacy: .public); installing")
                }
                needsInstall = true
            case .timedOut:
                _ = await channel.close()
                return .unreachable
            case .ended:
                let end = await channel.close()
                if end.status == 255 { return .unreachable }
                guard Self.isMissing(end), !installed else {
                    return .unavailable(.failed(Self.describe(end)), retryAfter: nil)
                }
                Self.logger.notice("No agent on the host; installing")
                needsInstall = true
            }
            guard needsInstall else { continue }
            status = .installing
            switch await AgentInstaller.install(on: remote, from: bundle) {
            case .installed:
                installed = true
            case let .unsupported(platform):
                return .unavailable(.unsupported(platform), retryAfter: .infinity)
            case let .failed(reason):
                return .unavailable(.failed("インストールできません（\(reason)）"), retryAfter: nil)
            }
        }
    }

    /// Whether the agent that says this build's version is another build:
    /// its file's SHA-256 differs from this build's copy for its platform.
    /// Without a copy for it (a build without agents) it is used as it is.
    private func isAnotherBuild(_ hello: AgentHello) async -> Bool {
        guard let expected = bundle.binary(forUname: "\(hello.kernel) \(hello.arch)")?.sha256 else { return false }
        guard let digest = AgentInstaller.digest(await remote.run(AgentInstaller.installedChecksumScript, input: nil)) else { return false }
        return digest != expected
    }

    /// The shell could not find or run the agent.
    static func isMissing(_ end: ChannelEnd) -> Bool {
        if end.status == 127 || end.status == 126 { return true }
        let text = end.errorOutput.lowercased()
        return text.contains("not found") || text.contains("no such file") || text.contains("exec format error")
    }

    static func describe(_ end: ChannelEnd) -> String {
        let line = end.errorOutput.split(whereSeparator: \.isNewline).first.map { String($0.prefix(120)) } ?? ""
        let status = end.status.map { "終了コード \($0)" } ?? "シグナルで終了"
        return line.isEmpty ? "エージェントが終了しました（\(status)）" : "\(line)（\(status)）"
    }

    // MARK: - Rounds

    private enum Exchange {
        case round(AgentRound)
        case unreachable
        case failed(String)
    }

    /// What a round asks the agent for: the open popover's processes, disk
    /// rates and GPUs, and a detail window's sensors and per-process disk
    /// traffic too.
    static func probes(for request: RoundRequest) -> Set<AgentRequest.Probe> {
        if request.detail { return [.processes, .disk, .gpu, .sensors, .processIO] }
        if request.processes { return [.processes, .disk, .gpu] }
        return []
    }

    private func exchange(_ request: RoundRequest, on channel: any AgentChannel) async -> Exchange {
        let id = nextID
        nextID = nextID >= AgentRequest.maximumID ? 1 : nextID + 1
        let line = AgentRequest(id: id, detail: request.detail, probes: Self.probes(for: request)).line
        guard channel.send(line) else {
            return await ended(channel)
        }
        let deadline = clock() + Self.replyTimeout
        while true {
            switch await channel.readLine(timeout: max(0.1, deadline - clock())) {
            case let .line(text):
                guard let reply = try? AgentLines.decode(AgentReply.self, from: text) else {
                    return .failed("エージェントの応答を読めません")
                }
                // A late reply to an earlier round.
                guard reply.id == id else { continue }
                if let round = reply.round { return .round(round) }
                return .failed(reply.error ?? "応答が空です")
            case .timedOut:
                return .unreachable
            case .ended:
                return await ended(channel)
            }
        }
    }

    private func ended(_ channel: any AgentChannel) async -> Exchange {
        let end = await channel.close()
        return end.status == 255 ? .unreachable : .failed(Self.describe(end))
    }
}
