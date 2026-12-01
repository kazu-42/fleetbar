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
    /// The fleetbar skill FleetBar copies into a server's skill folders.
    public let skills: SkillBundle?
    private let checksums = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    public init(directory: URL?, skills: SkillBundle? = nil) {
        self.directory = directory
        self.skills = skills
    }

    /// The app's agents and skill: in the bundle's Resources, or next to a
    /// bare binary (a build run from .build, where scripts/build-agents.sh
    /// puts the agents).
    public static func app() -> AgentBundle {
        let places = [Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()].compactMap(\.self)
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        let directory = places.map { $0.appending(path: "agents", directoryHint: .isDirectory) }.first(where: exists)
        let skills = places.map { $0.appending(path: "skills/fleetbar", directoryHint: .isDirectory) }.first(where: exists).flatMap(SkillBundle.load)
        return AgentBundle(directory: directory, skills: skills)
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

/// The fleetbar skill as this build carries it: its files, their SHA-256
/// and the version its SKILL.md gives.
public struct SkillBundle: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        /// Relative to the skill's folder: "SKILL.md", "references/schema.md".
        public var path: String
        public var url: URL
        public var sha256: String
    }

    public var version: String
    public var files: [File]

    public init(version: String, files: [File]) {
        self.version = version
        self.files = files
    }

    /// The skill in `directory`: SKILL.md and every file under
    /// references/; nil without a SKILL.md that gives its version.
    public static func load(_ directory: URL) -> SkillBundle? {
        let skill = directory.appending(path: "SKILL.md")
        guard let text = try? String(contentsOf: skill, encoding: .utf8), let version = SkillVersion.read(text) else { return nil }
        var paths = ["SKILL.md"]
        let references = directory.appending(path: "references", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: references.path(percentEncoded: false))) ?? []
        paths += names.filter { !$0.hasPrefix(".") }.sorted().map { "references/" + $0 }
        var files: [File] = []
        for path in paths {
            let url = directory.appending(path: path)
            guard let data = try? Data(contentsOf: url) else { return nil }
            files.append(File(path: path, url: url, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
        }
        return SkillBundle(version: version, files: files)
    }
}

/// fleetbar for a server's own agents, as FleetBar last found it there:
/// `~/.local/bin/fleetbar` (the agent answering as the CLI) and the
/// fleetbar skill in the folders the server's agents read.
public struct AgentCompanions: Sendable, Equatable {
    /// fleetbar's version there, once the link points at this agent.
    public var cli: String?
    /// The skill's version, when every copy there is this build's.
    public var skill: String?
    /// What could not be installed.
    public var problem: String?

    public init(cli: String? = nil, skill: String? = nil, problem: String? = nil) {
        self.cli = cli
        self.skill = skill
        self.problem = problem
    }

    /// One line for the settings.
    public var summary: String {
        var parts: [String] = []
        parts.append(cli.map { "fleetbar \($0)" } ?? "fleetbar なし")
        parts.append(skill.map { "スキル \($0)" } ?? "スキルなし")
        if let problem { parts.append("失敗: \(problem)") }
        return parts.joined(separator: "・")
    }
}

/// A server agent's stream for what FleetBar sends between rounds: the
/// fleet line that answers a refresh the server asked for. Safe from any
/// thread; the host's sampler attaches the stream while it is open.
public final class AgentLink: @unchecked Sendable {
    private let lock = NSLock()
    private var channel: (any AgentChannel)?

    public init() {}

    func attach(_ channel: any AgentChannel) {
        lock.withLock { self.channel = channel }
    }

    func detach(_ channel: any AgentChannel) {
        lock.withLock {
            if self.channel === channel { self.channel = nil }
        }
    }

    /// Writes `line`; false when no stream is open.
    public func send(_ line: String) -> Bool {
        let channel = lock.withLock { self.channel }
        return channel?.send(line) ?? false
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

    // Each install uploads under a name of its own (`token`), so two
    // installs at once (the app and a --check-windows run beside it, or two
    // Macs) never check or move each other's file: each checks its own and
    // renames it into place in one step. A file left by an install that
    // died on the way goes with the next one, after an hour.

    /// A fresh token: eight hex digits, safe in a shell word.
    public static func token() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }

    static func partial(_ token: String) -> String {
        ".fleetbar-agent.partial." + token
    }

    static func uploadScript(_ token: String) -> String {
        #"umask 077; mkdir -p "$HOME/.local/bin" && cd "$HOME/.local/bin" && { find . -maxdepth 1 -name '.fleetbar-agent.partial*' -mmin +60 -exec rm -f {} + 2>/dev/null; cat > "\#(partial(token))"; }"#
    }

    static func checksumScript(_ token: String) -> String {
        #"f="$HOME/.local/bin/\#(partial(token))"; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi"#
    }

    static func activateScript(_ token: String) -> String {
        #"cd "$HOME/.local/bin" && chmod 755 \#(partial(token)) && mv -f \#(partial(token)) fleetbar-agent"#
    }

    static func cleanupScript(_ token: String) -> String {
        #"rm -f "$HOME/.local/bin/\#(partial(token))""#
    }

    /// The installed agent's SHA-256: an agent that reports this build's
    /// version may still be another build of it.
    static let installedChecksumScript = #"f="$HOME/.local/bin/fleetbar-agent"; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi"#

    /// The first word of sha256sum's or shasum's line.
    static func digest(_ result: ProcessResult) -> String? {
        guard result.status == 0 else { return nil }
        return result.output.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
    }

    public static func install(on remote: any AgentRemote, from bundle: AgentBundle, token: String = token()) async -> Outcome {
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
        let upload = await remote.run(uploadScript(token), input: binary.url)
        guard upload.status == 0 else {
            _ = await remote.run(cleanupScript(token), input: nil)
            return .failed("転送できません" + detail(upload))
        }
        let checksum = await remote.run(checksumScript(token), input: nil)
        guard digest(checksum) == binary.sha256 else {
            _ = await remote.run(cleanupScript(token), input: nil)
            return .failed(checksum.status == 0 ? "チェックサムが一致しません" : "チェックサムを計算できません" + detail(checksum))
        }
        let activate = await remote.run(activateScript(token), input: nil)
        guard activate.status == 0 else {
            _ = await remote.run(cleanupScript(token), input: nil)
            return .failed("配置できません" + detail(activate))
        }
        return .installed
    }

    // MARK: fleetbar for the server's agents

    /// What is there now: the CLI's link, skill folders that are links of
    /// someone else's, and each skill file's SHA-256.
    static func companionCheckScript(files: [String]) -> String {
        #"cd "$HOME" || exit 1; sum() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d" " -f1; }; "#
            + #"if [ -L .local/bin/fleetbar ]; then echo "link $(readlink .local/bin/fleetbar)"; elif [ -e .local/bin/fleetbar ]; then echo "link-file"; else echo "link-none"; fi; "#
            + #"for d in \#(ServerPaths.skillFolders.joined(separator: " ")); do if [ -L "$d" ]; then echo "dir-link $d"; fi; done; "#
            + #"for f in \#(files.joined(separator: " ")); do if [ -f "$f" ]; then echo "file $(sum "$f") $f"; else echo "file - $f"; fi; done; exit 0"#
    }

    /// ~/.local/bin/fleetbar → fleetbar-agent, only where nothing is.
    static let linkScript = #"cd "$HOME/.local/bin" && [ ! -e fleetbar ] && [ ! -L fleetbar ] && ln -s fleetbar-agent fleetbar"#

    /// A skill file arrives under a temporary name of this install's in its
    /// folder…
    static func skillUploadScript(_ destination: String, token: String) -> String {
        let directory = (destination as NSString).deletingLastPathComponent
        let name = (destination as NSString).lastPathComponent
        return #"umask 077; mkdir -p "$HOME/\#(directory)" && cat > "$HOME/\#(directory)/.\#(name).partial.\#(token)""#
    }

    /// …and replaces the old one only when its SHA-256 is this build's.
    static func skillActivateScript(_ destination: String, sha256: String, token: String) -> String {
        let directory = (destination as NSString).deletingLastPathComponent
        let name = (destination as NSString).lastPathComponent
        return #"sum() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d" " -f1; }; "#
            + #"f="$HOME/\#(directory)/.\#(name).partial.\#(token)"; if [ "$(sum "$f")" = "\#(sha256)" ]; then mv -f "$f" "$HOME/\#(destination)"; else rm -f "$f"; exit 1; fi"#
    }

    /// Links ~/.local/bin/fleetbar to the agent and copies the fleetbar
    /// skill into the folders the server's agents read, each file checked
    /// against this build's SHA-256, and touches nothing else: a fleetbar
    /// or a skill folder that is not FleetBar's is left as it is.
    public static func installCompanions(on remote: any AgentRemote, skills: SkillBundle?, token: String = token()) async -> AgentCompanions {
        let files = skills?.files ?? []
        let destinations = ServerPaths.skillFolders.flatMap { folder in files.map { (folder: folder, file: $0) } }
        let check = await remote.run(companionCheckScript(files: destinations.map { "\($0.folder)/\($0.file.path)" }), input: nil)
        guard check.status == 0 else { return AgentCompanions(problem: "確認できません" + detail(check)) }
        var link = "link-none"
        var linkedFolders: Set<String> = []
        var hashes: [String: String] = [:]
        for line in check.output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 2).map(String.init)
            switch fields.first {
            case "link" where fields.count >= 2: link = fields[1]
            case "link-file", "link-none": link = fields[0]
            case "dir-link" where fields.count == 2: linkedFolders.insert(fields[1])
            case "file" where fields.count == 3: hashes[fields[2]] = fields[1]
            default: break
            }
        }
        var problems: [String] = []
        var cli: String?
        // Ours: the link to the agent next to it (relative, or by its full
        // path).
        if link == "fleetbar-agent" || link == "./fleetbar-agent" || link.hasSuffix("/.local/bin/fleetbar-agent") {
            cli = AgentProtocol.version
        } else if link == "link-none" {
            if await remote.run(linkScript, input: nil).status == 0 {
                cli = AgentProtocol.version
            } else {
                problems.append("~/.local/bin/fleetbar を作れません")
            }
        } else {
            problems.append("~/.local/bin/fleetbar は FleetBar のものではないので触れません")
        }
        var skillInstalled = skills != nil
        for (folder, file) in destinations where !linkedFolders.contains(folder) {
            let destination = "\(folder)/\(file.path)"
            guard hashes[destination] != file.sha256 else { continue }
            let upload = await remote.run(skillUploadScript(destination, token: token), input: file.url)
            let activated = upload.status == 0 ? await remote.run(skillActivateScript(destination, sha256: file.sha256, token: token), input: nil) : upload
            if activated.status != 0 {
                skillInstalled = false
                problems.append("~/\(destination) を置けません" + detail(activated))
            }
        }
        return AgentCompanions(cli: cli, skill: skillInstalled ? skills?.version : nil, problem: problems.first)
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
    private let link: AgentLink?
    private let events: (@Sendable (AgentEvent) -> Void)?
    private var channel: (any AgentChannel)?
    private var nextID = 1
    private var retryAt: Double = 0
    private var failures = 0
    /// The stream's companions were checked: once per connection, on its
    /// first round that shares the fleet.
    private var companionsChecked = false
    public private(set) var status: AgentStatus
    public private(set) var companions: AgentCompanions?
    /// `uname -s` of the connected agent, from its hello line.
    private var kernel: String?
    /// When the recorder is asked for its buckets next (the clock's
    /// seconds): at once on a connection, then every hour.
    private var nextHistory: Double = 0
    /// The recorder setting applied on this connection.
    private var recorderApplied: Bool?
    /// The recorder was asked for its buckets on this connection: only then
    /// is its service installed or restarted, so a restart never drops
    /// buckets FleetBar has not fetched.
    private var historyAsked = false
    /// Just after the ten minutes this connection began in, on `clock`:
    /// the recorder is asked again then, for the gap's last edge.
    private var resumeEdge: Double?
    /// This connection installed the agent: a recorder still runs the file
    /// it replaced.
    private var agentReplaced = false
    private var backfill: [HistoryBucket]?
    public private(set) var recorder: RecorderState?
    /// A recorder's history comes within this many seconds.
    static let historyTimeout: Double = 15
    /// How often a connected server's recorder is asked again, for its
    /// state (and anything FleetBar missed).
    static let historyInterval: Double = 3_600

    public init(
        remote: any AgentRemote,
        bundle: AgentBundle,
        fallback: any HostSampler,
        enabled: Bool = true,
        link: AgentLink? = nil,
        events: (@Sendable (AgentEvent) -> Void)? = nil,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.remote = remote
        self.bundle = bundle
        self.fallback = fallback
        self.enabled = enabled
        self.link = link
        self.events = events
        self.clock = clock
        status = enabled ? .checking : .off
    }

    public var agentStatus: AgentStatus? { status }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        guard enabled else { return await fallback.sample(request) }
        if channel == nil, clock() >= retryAt {
            switch await connect() {
            case let .connected(channel, version, kernel, installed):
                self.channel = channel
                channel.setEventHandler(events)
                link?.attach(channel)
                companionsChecked = false
                self.kernel = kernel
                agentReplaced = installed
                nextHistory = 0
                recorderApplied = nil
                historyAsked = false
                resumeEdge = nil
                status = .inUse(version: version)
                failures = 0
            case .unreachable:
                return .empty
            case let .unavailable(status, retry):
                giveUp(status, retryAfter: retry)
            }
        }
        if let channel {
            if request.fleet != nil, !companionsChecked {
                companionsChecked = true
                companions = await AgentInstaller.installCompanions(on: remote, skills: bundle.skills)
            }
            // What the recorder kept while FleetBar was away comes first, from
            // the recorder that ran then; then the setting is applied (which
            // restarts a recorder of another version).
            if request.recorder == true, let since = request.historySince, clock() >= nextHistory {
                await exchangeHistory(since: since, on: channel)
            }
            if let wanted = request.recorder, recorderApplied != wanted, !wanted || historyAsked {
                recorderApplied = wanted
                await applyRecorder(wanted)
            }
            switch await exchange(request, on: channel) {
            case let .round(round):
                return round.baseline ? .baseline : .reading(HostReading(agent: round, date: Date()))
            case .unreachable:
                drop(channel)
                _ = await channel.close()
                return .empty
            case let .failed(reason):
                drop(channel)
                let end = await channel.close()
                Self.logger.error("Agent failed: \(reason, privacy: .public); exit \(end.status.map(String.init) ?? "-", privacy: .public)")
                giveUp(.failed(reason), retryAfter: nil)
            }
        }
        return await fallback.sample(request)
    }

    public func takeBackfill() -> [HistoryBucket]? {
        defer { backfill = nil }
        return backfill
    }

    public func shutdown() async {
        if let channel {
            drop(channel)
            _ = await channel.close()
        }
        await fallback.shutdown()
    }

    /// The stream is no longer this sampler's: nothing more reaches it.
    private func drop(_ channel: any AgentChannel) {
        self.channel = nil
        channel.setEventHandler(nil)
        link?.detach(channel)
    }

    private func giveUp(_ status: AgentStatus, retryAfter: Double?) {
        self.status = status
        failures += 1
        let delay = retryAfter ?? min(Self.retryDelay * pow(2, Double(failures - 1)), Self.retryCap)
        retryAt = clock() + delay
    }

    // MARK: - Connecting

    private enum Connection {
        /// `installed`: the agent was installed on the way.
        case connected(any AgentChannel, version: String, kernel: String, installed: Bool)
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
                        return .connected(channel, version: hello.version, kernel: hello.kernel, installed: installed)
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
        let round = AgentRequest(id: id, detail: request.detail, probes: Self.probes(for: request)).line
        // The fleet's snapshot goes in the same write: it gets no reply, so
        // the round still costs one line each way.
        let line = request.fleet.map { $0 + "\n" + round } ?? round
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

    // MARK: - The recorder

    /// Asks the agent for the buckets the server's recorder kept from
    /// `since` on; they wait for the host's loop (`takeBackfill`), the
    /// recorder's state goes to `recorder`. A reply that does not come, or
    /// an agent that knows no history, leaves both as they are.
    private func exchangeHistory(since: Date, on channel: any AgentChannel) async {
        // Hourly, but first once the ten minutes FleetBar came back in are
        // over, so a gap's last edge fills within minutes.
        let now = clock()
        if !historyAsked {
            let wall = Date().timeIntervalSince1970
            let duration = HistoryTier.tenMinutes.duration
            resumeEdge = now + duration - wall.truncatingRemainder(dividingBy: duration) + 60
        }
        var wait = Self.historyInterval
        if let edge = resumeEdge {
            if edge > now {
                wait = min(wait, edge - now)
            } else {
                resumeEdge = nil
            }
        }
        nextHistory = now + wait
        historyAsked = true
        let id = nextID
        nextID = nextID >= AgentRequest.maximumID ? 1 : nextID + 1
        let started = clock()
        guard channel.send(AgentHistoryRequest(id: id, since: Int64(since.timeIntervalSince1970.rounded(.down))).line) else { return }
        let deadline = started + Self.historyTimeout
        while true {
            switch await channel.readLine(timeout: max(0.1, deadline - clock())) {
            case let .line(text):
                guard let reply = try? AgentLines.decode(AgentReply.self, from: text) else { return }
                // An agent that refuses the line answers without an id.
                if reply.id == nil, reply.error != nil { return }
                guard reply.id == id else { continue }
                guard let history = reply.history else { return }
                let now = Date()
                let buckets = history.buckets(since: since, now: now)
                backfill = (backfill ?? []) + buckets
                var state = recorder ?? RecorderState(service: history.recorder == nil ? .stopped : .running)
                state.status = history.recorder
                if history.recorder != nil {
                    state.service = .running
                    state.checked = now
                }
                recorder = state
                Self.logger.notice("Recorder answered with \(buckets.count, privacy: .public) buckets of \(text.utf8.count, privacy: .public) bytes in \(Int((self.clock() - started) * 1000), privacy: .public) ms")
                return
            case .timedOut, .ended:
                return
            }
        }
    }

    /// Installs and starts the recorder's service (`RecorderUnit`), or
    /// stops it and removes it with its history.
    private func applyRecorder(_ wanted: Bool) async {
        guard let kernel, let platform = RecorderUnit.Platform(kernel: kernel) else {
            recorder = RecorderState(service: .unsupported)
            return
        }
        guard wanted else {
            let result = await remote.run(RecorderUnit.disableScript(platform), input: nil)
            recorder = RecorderState(service: Self.lastLine(result) == "removed" ? .off : .failed(Self.detail(result)))
            return
        }
        let text = RecorderUnit.text(platform)
        let sha256 = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        // A recorder still running an agent this build replaced.
        let restart = agentReplaced || recorder?.status.map { $0.version != AgentProtocol.version } ?? false
        let file = FileManager.default.temporaryDirectory.appending(path: "fleetbar-recorder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try Data(text.utf8).write(to: file)
        } catch {
            recorder = RecorderState(service: .failed("一時ファイルを書けません"))
            return
        }
        let result = await remote.run(RecorderUnit.enableScript(platform, sha256: sha256, restart: restart), input: file)
        var state = recorder ?? RecorderState(service: .stopped)
        switch Self.lastLine(result) {
        case "active": state.service = .running
        case "inactive": state.service = .stopped
        default: state.service = .failed(Self.detail(result))
        }
        // Its state once it has had time to start: soon, not in an hour.
        // The service manager answered here, not the recorder: what it
        // last said and when stay as they are.
        nextHistory = min(nextHistory, clock() + 30)
        recorder = state
        Self.logger.notice("Recorder on the host: \(String(describing: state.service), privacy: .public)")
    }

    private static func lastLine(_ result: ProcessResult) -> String? {
        result.output.split(whereSeparator: \.isNewline).last.map(String.init)
    }

    private static func detail(_ result: ProcessResult) -> String {
        let line = (result.errorOutput.split(whereSeparator: \.isNewline).first ?? result.output.split(whereSeparator: \.isNewline).last).map { String($0.prefix(120)) }
        let status = result.status.map { "終了コード \($0)" } ?? "シグナルで終了"
        return line.map { "\($0)（\(status)）" } ?? status
    }

    private func ended(_ channel: any AgentChannel) async -> Exchange {
        let end = await channel.close()
        return end.status == 255 ? .unreachable : .failed(Self.describe(end))
    }
}
