import CryptoKit
import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import os
import Testing

/// A server as the agent's sampler sees it: what is installed in
/// ~/.local/bin, what its shell answers, and the agent's replies.
final class FakeHost: AgentRemote, @unchecked Sendable {
    struct State {
        var platform = "Linux x86_64"
        var reachable = true
        /// The installed agent's version; nil when there is none.
        var installed: String?
        /// The installed file's SHA-256.
        var installedSHA: String?
        /// The uploaded files' SHA-256 while they wait under their temporary
        /// names, by install token.
        var partials: [String: String] = [:]
        /// What sha256sum prints instead of the truth.
        var forgedChecksum: String?
        var uploadFails = false
        /// The agent answers rounds with this error instead of a round.
        var replyError: String?
        /// A reply to an earlier round comes first.
        var staleReply = false
        var scripts: [String] = []
        var uploads: [URL] = []
        var streams = 0
        var requests: [String] = []
        /// The fleet lines the agent was sent, in order.
        var fleetLines: [String] = []
        /// What the agent answers a history request with; nil refuses it,
        /// as an agent before the recorder does.
        var history: AgentHistory? = AgentHistory(recorder: nil, lines: [])
        /// The history requests' lines, in order.
        var historyRequests: [String] = []
        /// The recorder's service files uploaded, and what the service
        /// manager reports after the install script.
        var unitUploads: [String] = []
        var recorderAnswer = "active"
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    /// The agent streams started, last last.
    let channels = OSAllocatedUnfairLock<[FakeChannel]>(initialState: [])

    /// An install step and its token: "upload", "checksum", "activate" or
    /// "cleanup" of the agent's temporary file; nil for another script.
    static func installStep(_ script: String) -> (step: String, token: String)? {
        guard let range = script.range(of: ".fleetbar-agent.partial.") else { return nil }
        let token = String(script[range.upperBound...].prefix { $0.isHexDigit })
        for (step, make) in [("upload", AgentInstaller.uploadScript), ("checksum", AgentInstaller.checksumScript), ("activate", AgentInstaller.activateScript), ("cleanup", AgentInstaller.cleanupScript)] as [(String, (String) -> String)]
            where script == make(token)
        {
            return (step, token)
        }
        return nil
    }

    /// The scripts run, the install steps by name.
    var steps: [String] {
        state.withLock { $0.scripts }.map { script in
            if script == AgentInstaller.unameScript { return "uname" }
            if script == AgentInstaller.installedChecksumScript { return "installed-checksum" }
            return Self.installStep(script)?.step ?? script
        }
    }

    func run(_ script: String, input: URL?) async -> ProcessResult {
        state.withLock { state in
            state.scripts.append(script)
            if let (step, token) = Self.installStep(script) {
                switch step {
                case "upload":
                    guard !state.uploadFails, let input, let data = try? Data(contentsOf: input) else {
                        return ProcessResult(status: 1, output: "", errorOutput: "cat: write error: No space left on device\n")
                    }
                    state.uploads.append(input)
                    state.partials[token] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    return ProcessResult(status: 0, output: "")
                case "checksum":
                    guard let partial = state.partials[token] else {
                        return ProcessResult(status: 1, output: "", errorOutput: "sha256sum: /home/deploy/.local/bin/.fleetbar-agent.partial.\(token): No such file or directory\n")
                    }
                    return ProcessResult(status: 0, output: "\(state.forgedChecksum ?? partial)  /home/deploy/.local/bin/.fleetbar-agent.partial.\(token)\n")
                case "activate":
                    guard let partial = state.partials.removeValue(forKey: token) else { return ProcessResult(status: 1, output: "") }
                    state.installedSHA = partial
                    state.installed = AgentProtocol.version
                    return ProcessResult(status: 0, output: "")
                default:
                    state.partials[token] = nil
                    return ProcessResult(status: 0, output: "")
                }
            }
            switch script {
            case AgentInstaller.unameScript:
                return ProcessResult(status: 0, output: state.platform + "\n")
            case AgentInstaller.installedChecksumScript:
                guard let sha = state.installedSHA else { return ProcessResult(status: 1, output: "", errorOutput: "No such file or directory\n") }
                return ProcessResult(status: 0, output: "\(sha)  /home/deploy/.local/bin/fleetbar-agent\n")
            case _ where script.contains(RecorderUnit.linuxName) || script.contains(RecorderUnit.darwinLabel):
                if script.hasSuffix("echo removed") {
                    return ProcessResult(status: 0, output: "removed\n")
                }
                if let input, let data = try? Data(contentsOf: input) {
                    state.unitUploads.append(String(decoding: data, as: UTF8.self))
                }
                return ProcessResult(status: 0, output: state.recorderAnswer + "\n")
            default:
                return ProcessResult(status: 127, output: "")
            }
        }
    }

    func startStream() -> (any AgentChannel)? {
        let (reachable, installed) = state.withLock { state in
            state.streams += 1
            return (state.reachable, state.installed)
        }
        guard reachable else {
            return FakeChannel(host: self, lines: [], end: ChannelEnd(status: 255, errorOutput: "ssh: connect to host build port 22: Operation timed out\n"))
        }
        guard let installed else {
            return FakeChannel(host: self, lines: [], end: ChannelEnd(status: 127, errorOutput: "sh: 1: exec: /home/deploy/.local/bin/fleetbar-agent: not found\n"))
        }
        var hello = AgentHello(kernel: "Linux", arch: "x86_64")
        hello.version = installed
        let channel = FakeChannel(host: self, lines: [.line(AgentLines.encode(hello))], end: ChannelEnd(status: 0))
        channels.withLock { $0.append(channel) }
        return channel
    }

    /// The agent's reply lines to what one write sent: a fleet line gets
    /// none, each request its own.
    func replies(toWrite text: String) -> [String] {
        text.split(separator: "\n").flatMap { line -> [String] in
            if line.hasPrefix(FleetLine.prefix) {
                state.withLock { $0.fleetLines.append(String(line)) }
                return []
            }
            return replies(to: String(line))
        }
    }

    /// The agent's reply lines to one request line.
    func replies(to line: String) -> [String] {
        if line.hasPrefix(AgentHistoryRequest.keyword + " ") {
            let history = state.withLock { state in
                state.historyRequests.append(line)
                return state.history
            }
            guard let request = try? AgentHistoryRequest.parse(Array(line.utf8)), let history else {
                return [AgentSession.refusal(.malformed("unknown request"))]
            }
            return [AgentLines.encode(AgentReply(id: request.id, history: history))]
        }
        let (error, stale) = state.withLock { state in
            state.requests.append(line)
            return (state.replyError, state.staleReply)
        }
        guard let request = try? AgentRequest.parse(Array(line.utf8)) else {
            return [AgentSession.refusal(.malformed("bad"))]
        }
        if let error {
            return [AgentLines.encode(AgentReply(id: request.id, error: error))]
        }
        var lines: [String] = []
        if stale {
            lines.append(AgentLines.encode(AgentReply(id: request.id + 1000, round: Self.round(cpu: 99))))
        }
        lines.append(AgentLines.encode(AgentReply(id: request.id, round: Self.round(cpu: 12))))
        return lines
    }

    static func round(cpu: Double) -> AgentRound {
        AgentRound(
            hostname: "build-01",
            release: "Ubuntu 24.04.5 LTS",
            kernel: "Linux",
            uptime: 100,
            cpu: cpu,
            cores: 4,
            load: [0.5, 0.25, 0.1],
            memory: .init(used: 2e9, total: 8e9, swapUsed: 0, swapTotal: 0, parts: [.init(kind: "used", bytes: 2e9), .init(kind: "available", bytes: 6e9)]),
            disks: [.init(mount: "/", size: 100e9, used: 40e9, free: 55e9), .init(mount: "/run", size: 1e9, used: 0, free: 1e9)],
            interfaces: [.init(device: "ens4", receive: 1000, transmit: 200), .init(device: "docker0", receive: 50, transmit: 50)]
        )
    }
}

final class FakeChannel: AgentChannel, @unchecked Sendable {
    private let host: FakeHost
    private let state: OSAllocatedUnfairLock<(lines: [AgentLine], closed: Bool)>
    private let end: ChannelEnd
    private let events = OSAllocatedUnfairLock<(@Sendable (AgentEvent) -> Void)?>(initialState: nil)

    init(host: FakeHost, lines: [AgentLine], end: ChannelEnd) {
        self.host = host
        state = OSAllocatedUnfairLock(initialState: (lines, false))
        self.end = end
    }

    func send(_ line: String) -> Bool {
        guard !state.withLock({ $0.closed }) else { return false }
        let replies = host.replies(toWrite: line)
        state.withLock { $0.lines += replies.map(AgentLine.line) }
        return true
    }

    func setEventHandler(_ handler: (@Sendable (AgentEvent) -> Void)?) {
        events.withLock { $0 = handler }
    }

    /// The agent writes an event, as fleetbar's --refresh on its host makes it.
    func emit(_ event: AgentEvent) {
        events.withLock { $0 }?(event)
    }

    func readLine(timeout: Double) async -> AgentLine {
        state.withLock { state in
            state.lines.isEmpty ? .ended : state.lines.removeFirst()
        }
    }

    func close() async -> ChannelEnd {
        state.withLock { $0.closed = true }
        return end
    }
}

/// MachineStatus's place: counts its rounds and answers each.
final class FakeFallback: HostSampler {
    var rounds = 0

    func sample(_ request: RoundRequest) async -> RoundResult {
        rounds += 1
        return .empty
    }
}

@Suite(.serialized) struct AgentHostSamplerTests {
    private let host = FakeHost()
    private let fallback = FakeFallback()
    private let clock = OSAllocatedUnfairLock(initialState: 1000.0)

    private func bundle() throws -> AgentBundle {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-agents-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("linux agent".utf8).write(to: directory.appending(path: "fleetbar-agent-linux-x86_64"))
        try Data("mac agent".utf8).write(to: directory.appending(path: "fleetbar-agent-darwin-arm64"))
        return AgentBundle(directory: directory)
    }

    private func sampler(enabled: Bool = true) throws -> AgentHostSampler {
        let clock = clock
        return AgentHostSampler(remote: host, bundle: try bundle(), fallback: fallback, enabled: enabled, clock: { clock.withLock { $0 } })
    }

    /// This build's agent, installed on the host before the test.
    private func installCurrent() {
        let sha = SHA256.hash(data: Data("linux agent".utf8)).map { String(format: "%02x", $0) }.joined()
        host.state.withLock { $0.installed = AgentProtocol.version; $0.installedSHA = sha }
    }

    private func advance(_ seconds: Double) {
        clock.withLock { $0 += seconds }
    }

    @Test func aHostWithoutTheAgentGetsItInstalledThenRead() async throws {
        let sampler = try sampler()
        #expect(sampler.status == .checking)
        let result = await sampler.sample(RoundRequest(processes: false))
        guard case let .reading(reading) = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
        #expect(fallback.rounds == 0)
        let state = host.state.withLock { $0 }
        #expect(host.steps == ["uname", "upload", "checksum", "activate"])
        #expect(state.uploads.map(\.lastPathComponent) == ["fleetbar-agent-linux-x86_64"])
        #expect(state.installed == AgentProtocol.version)
        #expect(state.streams == 2)
        #expect(reading.hostname == "build-01")
        #expect(reading.cpuPercent == 12)
        // FleetBar's filters run on the agent's raw lists.
        #expect(reading.disks.map(\.mountPoint) == ["/"])
        #expect(reading.receiveBytesPerSecond == 1000)

        // The stream stays open: the next round starts nothing.
        _ = await sampler.sample(RoundRequest(processes: true))
        #expect(host.state.withLock { $0.streams } == 2)
        #expect(host.state.withLock { $0.requests.count } == 2)
    }

    @Test func anOutdatedAgentIsReplaced() async throws {
        host.state.withLock { $0.installed = "0.9.0" }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
        #expect(host.steps.contains("activate"))
    }

    @Test func aCurrentAgentIsUsedAsItIs() async throws {
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
        // Only its file's checksum is read.
        #expect(host.state.withLock { $0.scripts } == [AgentInstaller.installedChecksumScript])
    }

    @Test func anotherBuildOfTheSameVersionIsReplaced() async throws {
        host.state.withLock { $0.installed = AgentProtocol.version; $0.installedSHA = String(repeating: "a", count: 64) }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
        let state = host.state.withLock { $0 }
        #expect(host.steps == ["installed-checksum", "uname", "upload", "checksum", "activate"])
        #expect(state.streams == 2)
    }

    @Test func aCopyThatDoesNotMatchIsRemovedAndMachineStatusReads() async throws {
        host.state.withLock { $0.forgedChecksum = String(repeating: "0", count: 64) }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .failed("インストールできません（チェックサムが一致しません）"))
        #expect(fallback.rounds == 1)
        let state = host.state.withLock { $0 }
        #expect(host.steps.last == "cleanup")
        #expect(!host.steps.contains("activate"))
        #expect(state.partials.isEmpty && state.installed == nil)
        // Not tried again until the delay has passed.
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(host.state.withLock { $0.streams } == 1)
        #expect(fallback.rounds == 2)
        advance(AgentHostSampler.retryDelay)
        host.state.withLock { $0.forgedChecksum = nil }
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
        #expect(fallback.rounds == 2)
    }

    @Test func twoInstallsAtOnceDoNotTakeEachOthersFile() async throws {
        // The app and a --check-windows run beside it install together: their
        // steps interleave on the host, each with a temporary file of its own.
        let bundle = try bundle()
        let first = AgentInstaller.token()
        let second = AgentInstaller.token()
        #expect(first != second)
        #expect(first.count == 8 && first.allSatisfy(\.isHexDigit))
        let binary = try #require(bundle.binary(forUname: "Linux x86_64"))
        _ = await host.run(AgentInstaller.uploadScript(first), input: binary.url)
        _ = await host.run(AgentInstaller.uploadScript(second), input: binary.url)
        let firstSum = await host.run(AgentInstaller.checksumScript(first), input: nil)
        #expect(AgentInstaller.digest(firstSum) == binary.sha256)
        #expect(await host.run(AgentInstaller.activateScript(first), input: nil).status == 0)
        // Before, the second install found the first one's file moved away
        // ("チェックサムを計算できません: sha256sum: …partial: No such file").
        let secondSum = await host.run(AgentInstaller.checksumScript(second), input: nil)
        #expect(AgentInstaller.digest(secondSum) == binary.sha256)
        #expect(await host.run(AgentInstaller.activateScript(second), input: nil).status == 0)
        #expect(host.state.withLock { $0.partials.isEmpty })
        // The upload clears a temporary file an install that died left, after
        // an hour, and nothing that is not one.
        #expect(AgentInstaller.uploadScript(first).contains(#"-name '.fleetbar-agent.partial*' -mmin +60"#))
    }

    @Test func aFailedUploadLeavesNothingBehind() async throws {
        host.state.withLock { $0.uploadFails = true }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .failed("インストールできません（転送できません: cat: write error: No space left on device）"))
        #expect(host.steps.last == "cleanup")
        #expect(fallback.rounds == 1)
    }

    @Test func aPlatformWithoutAnAgentIsNeverTriedAgain() async throws {
        host.state.withLock { $0.platform = "FreeBSD amd64" }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .unsupported("FreeBSD amd64"))
        #expect(host.state.withLock { $0.uploads }.isEmpty)
        advance(1_000_000)
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(host.state.withLock { $0.streams } == 1)
        #expect(fallback.rounds == 2)
    }

    @Test func anUnreachableHostFailsItsRoundOnce() async throws {
        host.state.withLock { $0.reachable = false }
        let sampler = try sampler()
        #expect(await sampler.sample(RoundRequest(processes: false)) == .empty)
        // No second wait through MachineStatus, and the agent is not blamed.
        #expect(fallback.rounds == 0)
        #expect(sampler.status == .checking)
        host.state.withLock { $0.reachable = true }
        installCurrent()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
    }

    @Test func anAgentThatFailsHandsTheRoundToMachineStatus() async throws {
        installCurrent()
        host.state.withLock { $0.replyError = "could not read the host's statistics" }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(sampler.status == .failed("could not read the host's statistics"))
        #expect(fallback.rounds == 1)
        host.state.withLock { $0.replyError = nil }
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(fallback.rounds == 2)
        advance(AgentHostSampler.retryDelay)
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(fallback.rounds == 2)
        #expect(sampler.status == .inUse(version: AgentProtocol.version))
    }

    @Test func aLateReplyIsNotTakenForTheRound() async throws {
        installCurrent()
        host.state.withLock { $0.staleReply = true }
        let sampler = try sampler()
        guard case let .reading(reading) = await sampler.sample(RoundRequest(processes: false)) else {
            Issue.record("expected a reading")
            return
        }
        #expect(reading.cpuPercent == 12)
    }

    @Test func theProbesFollowWhatIsOnScreen() async throws {
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        _ = await sampler.sample(RoundRequest(processes: true))
        _ = await sampler.sample(RoundRequest(processes: false, detail: true))
        #expect(host.state.withLock { $0.requests } == [
            "round 1 detail=0 probes=-",
            "round 2 detail=0 probes=procs,disk,gpu",
            "round 3 detail=1 probes=procs,disk,gpu,sensors,procio",
        ])
    }

    @Test func agentsTurnedOffLeaveEveryRoundToMachineStatus() async throws {
        let sampler = try sampler(enabled: false)
        #expect(sampler.status == .off)
        _ = await sampler.sample(RoundRequest(processes: true))
        #expect(fallback.rounds == 1)
        #expect(host.state.withLock { $0.streams } == 0)
    }

    @Test func aRoundCarriesTheFleetLineAndTheLinkAndEventsReachTheStream() async throws {
        installCurrent()
        let link = AgentLink()
        let events = OSAllocatedUnfairLock<[AgentEvent]>(initialState: [])
        let clock = clock
        let sampler = AgentHostSampler(
            remote: host, bundle: try bundle(), fallback: fallback, link: link,
            events: { event in events.withLock { $0.append(event) } },
            clock: { clock.withLock { $0 } }
        )
        // Nothing can be pushed before the stream is open.
        #expect(!link.send("fleet {}"))
        let result = await sampler.sample(RoundRequest(processes: false, fleet: "fleet {\"v\":1}"))
        guard case .reading = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        // The fleet line went with the round's request, in one write.
        #expect(host.state.withLock { $0.fleetLines } == ["fleet {\"v\":1}"])
        #expect(host.state.withLock { $0.requests.count } == 1)
        // Between rounds the link reaches the open stream, and the stream's
        // events come back.
        #expect(link.send("fleet {\"v\":1,\"refreshed\":3}"))
        #expect(host.state.withLock { $0.fleetLines.count } == 2)
        host.channels.withLock { $0.last }?.emit(AgentEvent(id: 3))
        #expect(events.withLock { $0 } == [AgentEvent(id: 3)])
        // Sharing checks fleetbar for the server's own agents once per
        // connection (this made-up host answers no such check).
        let checks = { self.host.state.withLock { $0.scripts.filter { $0.contains("dir-link") }.count } }
        #expect(checks() == 1)
        #expect(sampler.companions?.problem != nil)
        _ = await sampler.sample(RoundRequest(processes: false, fleet: "fleet {\"v\":1}"))
        #expect(checks() == 1)
        // A stream that is closed takes nothing more, and sends nothing.
        await sampler.shutdown()
        #expect(!link.send("fleet {}"))
        host.channels.withLock { $0.last }?.emit(AgentEvent(id: 4))
        #expect(events.withLock { $0.count } == 1)
    }

    @Test func withoutSharingNoFleetLineGoesAndNothingIsChecked() async throws {
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        #expect(host.state.withLock { $0.fleetLines }.isEmpty)
        #expect(!host.state.withLock { $0.scripts.contains { $0.contains("dir-link") } })
        #expect(sampler.companions == nil)
    }

    // MARK: The recorder

    /// 2026-11-30 00:00 UTC: in the past, as a recorder's buckets are.
    static let noon = Date(timeIntervalSince1970: 1_795_996_800)

    static func recorded(_ minutes: Double, cpu: Double) -> HistoryBucket {
        var bucket = HistoryBucket(start: noon.addingTimeInterval(minutes * 60), tier: .tenMinutes, source: .recorder)
        bucket.add(answered: true, values: [(.cpu, cpu)])
        return bucket
    }

    @Test func aConnectionFetchesWhatTheRecorderKeptAndInstallsItsService() async throws {
        installCurrent()
        let status = RecorderStatus(version: AgentProtocol.version, interval: 600, newest: Int64(Self.noon.timeIntervalSince1970) + 1_200, pending: 0, started: 1_796_000_000)
        host.state.withLock {
            $0.history = AgentHistory(recorder: status, lines: [Self.recorded(0, cpu: 10).line, Self.recorded(10, cpu: 20).line, Self.recorded(20, cpu: 30).line])
        }
        let sampler = try sampler()
        let request = RoundRequest(processes: false, recorder: true, historySince: Self.noon)
        let result = await sampler.sample(request)
        guard case .reading = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        // The history request first, from where FleetBar's history ends.
        let state = host.state.withLock { $0 }
        #expect(state.historyRequests.count == 1)
        #expect(state.historyRequests.first?.hasSuffix(" since=\(Int(Self.noon.timeIntervalSince1970))") == true)
        #expect(state.requests.last?.hasPrefix("round ") == true)
        let backfill = sampler.takeBackfill()
        #expect(backfill?.map { $0[.cpu]?.mean } == [10, 20, 30])
        #expect(sampler.takeBackfill() == nil)
        // The unit as this build writes it, checked by its SHA-256.
        #expect(state.unitUploads == [RecorderUnit.linux])
        let sha = SHA256.hash(data: Data(RecorderUnit.linux.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(state.scripts.last == RecorderUnit.enableScript(.linux, sha256: sha, restart: false))
        #expect(sampler.recorder?.service == .running)
        #expect(sampler.recorder?.status == status)

        // The next rounds ask nothing more until the recorder has started
        // (30 s after the install), then once the ten minutes this
        // connection began in are over (at most 11 minutes: a gap's last
        // edge), then once an hour.
        _ = await sampler.sample(request)
        #expect(host.state.withLock { $0.historyRequests.count } == 1)
        advance(31)
        _ = await sampler.sample(request)
        #expect(host.state.withLock { $0.historyRequests.count } == 2)
        advance(11 * 60)
        _ = await sampler.sample(request)
        #expect(host.state.withLock { $0.historyRequests.count } == 3)
        advance(1_800)
        _ = await sampler.sample(request)
        #expect(host.state.withLock { $0.historyRequests.count } == 3)
        advance(1_800)
        _ = await sampler.sample(request)
        #expect(host.state.withLock { $0.historyRequests.count } == 4)
        // The service is installed once per connection.
        #expect(host.state.withLock { $0.unitUploads.count } == 1)
    }

    @Test func aRecorderOfAnotherVersionIsRestartedAndOneThatStoppedIsReported() async throws {
        installCurrent()
        host.state.withLock {
            $0.history = AgentHistory(recorder: RecorderStatus(version: "1.1.9", interval: 600, newest: nil, pending: 0, started: 1), lines: [])
            $0.recorderAnswer = "inactive"
        }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false, recorder: true, historySince: Self.noon))
        let sha = SHA256.hash(data: Data(RecorderUnit.linux.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(host.state.withLock { $0.scripts.last } == RecorderUnit.enableScript(.linux, sha256: sha, restart: true))
        #expect(sampler.recorder?.service == .stopped)
    }

    @Test func aRecorderIsRestartedWhenItsAgentWasJustReplaced() async throws {
        // No agent yet: this connection installs it, the recorder already ran.
        host.state.withLock {
            $0.history = AgentHistory(recorder: RecorderStatus(version: AgentProtocol.version, interval: 600, newest: nil, pending: 0, started: 1), lines: [])
        }
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false, recorder: true, historySince: Self.noon))
        let sha = SHA256.hash(data: Data(RecorderUnit.linux.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(host.state.withLock { $0.scripts.last } == RecorderUnit.enableScript(.linux, sha256: sha, restart: true))
    }

    @Test func switchedOffTheRecorderIsRemovedWithItsHistoryAndNothingIsAsked() async throws {
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false, recorder: false, historySince: Self.noon))
        let state = host.state.withLock { $0 }
        #expect(state.historyRequests.isEmpty)
        #expect(state.scripts.last == RecorderUnit.disableScript(.linux))
        #expect(state.unitUploads.isEmpty)
        #expect(sampler.recorder?.service == .off)
        // Not again on the same connection.
        _ = await sampler.sample(RoundRequest(processes: false, recorder: false, historySince: Self.noon))
        #expect(host.state.withLock { $0.scripts.filter { $0 == RecorderUnit.disableScript(.linux) }.count } == 1)
    }

    @Test func theServiceIsInstalledOnlyOnceTheRecorderWasAskedForItsBuckets() async throws {
        // The first round of a launch comes before the history is read back
        // from disk: no history request, so no install (it would restart
        // the recorder and drop what it holds).
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false, recorder: true, historySince: nil))
        #expect(host.state.withLock { $0.unitUploads.isEmpty && $0.historyRequests.isEmpty })
        _ = await sampler.sample(RoundRequest(processes: false, recorder: true, historySince: Self.noon))
        let state = host.state.withLock { $0 }
        #expect(state.historyRequests.count == 1)
        #expect(state.unitUploads.count == 1)
        // Switching it off needs no history first.
        _ = await sampler.sample(RoundRequest(processes: false, recorder: false, historySince: nil))
        #expect(host.state.withLock { $0.scripts.last } == RecorderUnit.disableScript(.linux))
    }

    @Test func theCheckTimeIsWhenTheRecorderItselfLastAnswered() async throws {
        installCurrent()
        let status = RecorderStatus(version: AgentProtocol.version, interval: 600, newest: Int64(Self.noon.timeIntervalSince1970), pending: 0, started: 1)
        host.state.withLock { $0.history = AgentHistory(recorder: status, lines: []) }
        let sampler = try sampler()
        let request = RoundRequest(processes: false, recorder: true, historySince: Self.noon)
        let before = Date()
        _ = await sampler.sample(request)
        // Heard from the recorder; the install that follows is the service
        // manager's answer, not the recorder's, and changes no time.
        let heard = try #require(sampler.recorder?.checked)
        #expect(heard >= before && heard <= Date())
        // As status and doctor show it an hour later.
        let snapshot = try #require(sampler.recorder?.snapshot(now: heard.addingTimeInterval(3_590)))
        #expect(snapshot.checkedAgeSeconds == 3_590)
        #expect(snapshot.version == AgentProtocol.version)
        // The agent answers but the recorder does not: no status, no time
        // to show, nothing aged that is not there.
        host.state.withLock { $0.history = AgentHistory(recorder: nil, lines: []) }
        advance(31)
        _ = await sampler.sample(request)
        #expect(sampler.recorder?.status == nil)
        #expect(sampler.recorder?.snapshot(now: Date()) == FleetSnapshot.Agent.Recorder(state: "running"))
    }

    @Test func anAgentThatKnowsNoHistoryStillReadsTheRound() async throws {
        installCurrent()
        host.state.withLock { $0.history = nil }
        let sampler = try sampler()
        let result = await sampler.sample(RoundRequest(processes: false, recorder: true, historySince: Self.noon))
        guard case .reading = result else {
            Issue.record("expected a reading, got \(result)")
            return
        }
        #expect(sampler.takeBackfill() == nil)
    }

    @Test func withoutTheSettingKnownNothingIsInstalledOrAsked() async throws {
        installCurrent()
        let sampler = try sampler()
        _ = await sampler.sample(RoundRequest(processes: false))
        let state = host.state.withLock { $0 }
        #expect(state.historyRequests.isEmpty)
        #expect(state.scripts == [AgentInstaller.installedChecksumScript])
        #expect(sampler.recorder == nil)
    }

    @Test func eachPlatformHasItsFile() {
        #expect(AgentBundle.fileName(forUname: "Linux x86_64") == "fleetbar-agent-linux-x86_64")
        #expect(AgentBundle.fileName(forUname: "Linux aarch64") == "fleetbar-agent-linux-aarch64")
        #expect(AgentBundle.fileName(forUname: "Darwin arm64") == "fleetbar-agent-darwin-arm64")
        #expect(AgentBundle.fileName(forUname: "Linux armv7l") == nil)
        #expect(AgentBundle.fileName(forUname: "FreeBSD amd64") == nil)
        #expect(AgentBundle.fileName(forUname: "Linux x86_64 extra") == nil)
    }
}

@Suite struct AgentReadingTests {
    /// This Mac's reading, through a Mac agent's line and back, is the
    /// reading FleetBar shows of a Mac it reads by agent.
    @Test func aMacReadingSurvivesTheLine() throws {
        let date = Date(timeIntervalSinceReferenceDate: 815_000_000)
        var reading = HostReading(
            hostname: "studio.local",
            release: "macOS 26.6.1",
            kernel: "Darwin",
            uptimeSeconds: 3600,
            cpuPercent: 23.5,
            cores: 2,
            load1: 1.25,
            load5: 1.5,
            load15: 1.75,
            memoryUsedBytes: 30e9,
            memoryTotalBytes: 64e9,
            swapUsedBytes: 1e9,
            swapTotalBytes: 2e9,
            disks: [DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 1e12, usedBytes: 4e11, freeBytes: 5e11)],
            receiveBytesPerSecond: 1200,
            transmitBytesPerSecond: 300,
            topProcesses: [ProcessUsage(pid: 10, command: "Xcode", user: "me", cpuPercent: 80, residentBytes: 2e9, commandLine: "/Applications/Xcode.app/Contents/MacOS/Xcode")],
            date: date,
            cpuBreakdown: CPUBreakdown(user: 15, system: 8.5, nice: 0),
            coreUsage: [30, 17],
            memoryBreakdown: MemoryBreakdown(parts: [.init(kind: .app, bytes: 20e9), .init(kind: .wired, bytes: 5e9), .init(kind: .compressed, bytes: 5e9), .init(kind: .cached, bytes: 10e9), .init(kind: .free, bytes: 24e9)], pressure: .warning),
            interfaces: [InterfaceTraffic(device: "en0", receive: 1200, transmit: 300, isPhysical: true), InterfaceTraffic(device: "utun3", receive: 5, transmit: 5, isPhysical: false)],
            processTable: ProcessTable(
                byCPU: [ProcessUsage(pid: 10, command: "Xcode", user: "me", cpuPercent: 80, residentBytes: 2e9, commandLine: "/Applications/Xcode.app/Contents/MacOS/Xcode")],
                byMemory: [ProcessUsage(pid: 11, command: "Safari", user: "me", cpuPercent: 1, residentBytes: 3e9)],
                date: date,
                allUsers: false
            ),
            gpus: [GPUReading(name: "Apple M4", vendor: .apple, deviceUtilization: 12, rendererUtilization: 10, tilerUtilization: 4, memoryUsedBytes: 1e9, memoryLimitBytes: 40e9, coreCount: 10)]
        )
        reading.coreLevels = [CoreLevel(name: "Performance", logicalCores: 1), CoreLevel(name: "Efficiency", logicalCores: 1)]
        reading.diskIO = DiskIO(readBytesPerSecond: 1000, writeBytesPerSecond: 2000, totalRead: 1e10, totalWritten: 2e10)
        reading.battery = BatteryReading(level: 0.8, onAC: true, isCharging: true, isCharged: false, minutesRemaining: 40, health: 92, cycles: 120)
        reading.primaryInterface = PrimaryInterface(name: "en0", isUp: true, localAddress: "192.168.1.20")
        reading.temperatures = [TemperatureReading(chip: "nvme", label: "Composite", celsius: 40)]
        reading.processIO = [ProcessIOUsage(pid: 10, command: "Xcode", readBytesPerSecond: 100, writeBytesPerSecond: 200)]

        let line = AgentLines.encode(AgentReply(id: 3, round: AgentRound(reading: reading)))
        let round = try #require(try AgentLines.decode(AgentReply.self, from: line).round)
        #expect(HostReading(agent: round, date: date) == reading)
    }

    @Test func aLinuxRoundReadsAsTheCommandsReadIt() {
        let reading = HostReading(agent: FakeHost.round(cpu: 12), date: Date())
        #expect(reading.kernel == "Linux")
        #expect(reading.disks.map(\.mountPoint) == ["/"])
        #expect(reading.disks.first?.percent == 43)
        // docker0 is a bridge: its traffic also crossed ens4.
        #expect(reading.receiveBytesPerSecond == 1000 && reading.transmitBytesPerSecond == 200)
        #expect(reading.interfaces.map(\.isPhysical) == [true, false])
        #expect(reading.memoryBreakdown?.bytes(.available) == 6e9)
        #expect(reading.loadPerCore == 0.125)
        #expect(reading.processTable == nil && reading.topProcesses.isEmpty)
    }
}
