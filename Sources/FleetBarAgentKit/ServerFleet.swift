#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

// fleetbar on a server: `~/.local/bin/fleetbar` is a link to the agent,
// which answers as the CLI when it is started by that name. The other
// hosts come from the snapshot the owner's Mac sends the agent's stream
// with each round (`AgentFleet` keeps it and serves it on a socket only
// the user can reach); the server itself from its own reading, taken
// there and then (`source: "self"`). Without a stream (the Mac asleep or
// away, FleetBar quit) only the server's own reading is current, and the
// answer says so.

/// Where fleetbar's files are on a server.
public enum ServerPaths {
    /// The stream's socket: under the home's cache, the same for the
    /// stream ssh starts and for an agent's shell whatever its HOME.
    public static func socket(home: String = FleetSystem.home) -> String {
        let path = home + "/.cache/fleetbar/fleetbar.sock"
        if path.utf8.count <= SnapshotSocket.maximumPathLength { return path }
        return "/tmp/fleetbar-\(getuid())/fleetbar.sock"
    }

    /// The CLI's link to the agent.
    public static func cli(home: String = FleetSystem.home) -> String {
        home + "/.local/bin/fleetbar"
    }

    /// The skill folders FleetBar keeps the fleetbar skill in, relative to
    /// the home: Codex and the agents' shared folder, and Claude Code's.
    public static let skillFolders = [".agents/skills/fleetbar", ".claude/skills/fleetbar"]
}

/// The version a skill's SKILL.md gives in its frontmatter
/// (`metadata:` / `  version: "2"`); nil when it gives none.
public enum SkillVersion {
    public static func read(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---" else { return nil }
        var inMetadata = false
        for line in lines.dropFirst() {
            if line == "---" { break }
            if line.hasPrefix("metadata:") {
                inMetadata = true
                continue
            }
            if inMetadata {
                guard line.hasPrefix(" ") || line.hasPrefix("\t") else {
                    inMetadata = false
                    continue
                }
                let field = FleetText.trimmed(line)
                if field.hasPrefix("version:") {
                    let value = FleetText.trimmed(field.dropFirst("version:".count))
                    let unquoted = value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 ? String(value.dropFirst().dropLast()) : value
                    return unquoted.isEmpty ? nil : unquoted
                }
            }
        }
        return nil
    }

    public static func installed(at folder: String) -> String? {
        FleetSystem.readFile(folder + "/SKILL.md").flatMap(read)
    }
}

// MARK: - The stream's side

/// What the agent's stream keeps of the fleet for fleetbar on its host:
/// the Mac's latest `fleet` line and when it came, and the refreshes
/// waiting for the Mac's answer. It serves them on the socket from the
/// first line on; the newest stream on a host takes the socket over (an
/// older one may be left from a connection that died while the Mac
/// slept), and a stream whose socket file disappeared serves again on its
/// next line.
public final class AgentFleet: @unchecked Sendable {
    /// Writes an event line to FleetBar; false when the channel is gone.
    public typealias Emit = @Sendable (String) -> Bool

    /// fleetbar's refreshes reach the Mac at most this often; a refresh
    /// asked for sooner waits for the one already asked.
    public static let refreshInterval: Double = 5

    private struct Waiter {
        var id: Int
        var event: Int
        var continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var line: FleetLine?
        var receivedAt: Double?
        var nextEvent = 1
        var lastEvent: (id: Int, at: Double)?
        var waiters: [Waiter] = []
        var nextWaiter = 0
        var served = false
    }

    public let socketPath: String
    private let emit: Emit
    private let clock: @Sendable () -> Double
    private let log: (@Sendable (String) -> Void)?
    private let state = Locked(State())
    private let server: SnapshotServer

    public init(socketPath: String = ServerPaths.socket(), emit: @escaping Emit, clock: @escaping @Sendable () -> Double = { FleetSystem.uptime }, log: (@Sendable (String) -> Void)? = nil) {
        self.socketPath = socketPath
        self.emit = emit
        self.clock = clock
        self.log = log
        let box = Locked<AgentFleet?>(nil)
        server = SnapshotServer(path: socketPath, log: log) { request in
            guard let fleet = box.withLock({ $0 }) else { return SnapshotFailure(error: "the stream is ending").line.dropLast() }
            return await fleet.answer(request)
        }
        box.withLock { $0 = self }
    }

    /// A `fleet` line's payload from FleetBar: nil when it was taken,
    /// otherwise why it was refused (the last good line is kept).
    public func receive(_ payload: some Collection<UInt8>) -> String? {
        let line: FleetLine
        do {
            line = try FleetLine.parse(payload)
        } catch {
            return error.message
        }
        let now = clock()
        let ready = state.withLock { state -> [Waiter] in
            state.line = line
            state.receivedAt = now
            let answered = line.refreshed ?? 0
            let ready = state.waiters.filter { $0.event <= answered }
            state.waiters.removeAll { $0.event <= answered }
            return ready
        }
        ready.forEach { $0.continuation.resume(returning: true) }
        serve()
        return nil
    }

    /// The socket, on the first line and again when its file is gone.
    private func serve() {
        if server.isRunning {
            if server.ownsPath { return }
            var status = stat()
            // Another stream's now: leave it, it is the newer one.
            if lstat(socketPath, &status) == 0 { return }
            server.stop()
        }
        let first = state.withLock { state -> Bool in
            defer { state.served = true }
            return !state.served
        }
        do {
            try server.start(takeOver: first)
        } catch {
            log?("fleetbar-agent: cannot serve \(socketPath): \(error)")
        }
    }

    /// What the socket answers.
    public var current: ServerFleetState {
        state.withLock { state in
            ServerFleetState(line: state.line, receivedSecondsAgo: state.receivedAt.map { max(0, clock() - $0) })
        }
    }

    /// The answer to fleetbar on this host.
    public func answer(_ request: SnapshotRequest) async -> Data {
        switch request.request {
        case .snapshot:
            return Self.encode(current)
        case .refresh:
            var state = current
            // A Mac that has gone quiet is not asked: the answer would not come.
            guard state.macIsReporting else {
                state.refreshed = false
                return Self.encode(state)
            }
            switch requestRefresh(hosts: request.hosts) {
            case .fresh:
                state.refreshed = true
                return Self.encode(state)
            case .gone:
                state.refreshed = false
                return Self.encode(state)
            case let .waiting(event):
                let answered = await wait(for: event, timeout: min(request.timeout ?? SnapshotRequest.defaultTimeout, SnapshotRequest.maximumTimeout))
                state = current
                state.refreshed = answered
                return Self.encode(state)
            }
        }
    }

    enum Refresh: Equatable {
        /// Wait for the line that answers this event.
        case waiting(Int)
        /// A refresh was answered less than `refreshInterval` ago: what
        /// the Mac sent then is as fresh as another would be.
        case fresh
        /// The channel to FleetBar is gone.
        case gone
    }

    /// Asks FleetBar for a refresh, joins the one asked less than
    /// `refreshInterval` ago, or finds the last one answered recently
    /// enough.
    func requestRefresh(hosts: [String]?) -> Refresh {
        let now = clock()
        let decision = state.withLock { state -> (Refresh, send: Bool) in
            if let last = state.lastEvent, now - last.at < Self.refreshInterval {
                return (state.line?.refreshed ?? 0) >= last.id ? (.fresh, false) : (.waiting(last.id), false)
            }
            let id = state.nextEvent
            state.nextEvent = id >= AgentRequest.maximumID ? 1 : id + 1
            state.lastEvent = (id, now)
            return (.waiting(id), true)
        }
        guard decision.send, case let .waiting(id) = decision.0 else { return decision.0 }
        return emit(AgentLines.encode(AgentEvent(id: id, hosts: hosts))) ? .waiting(id) : .gone
    }

    /// True once a line answers `event`, false after `timeout` seconds.
    private func wait(for event: Int, timeout: Double) async -> Bool {
        let id = state.withLock { state in
            defer { state.nextWaiter += 1 }
            return state.nextWaiter
        }
        return await withCheckedContinuation { continuation in
            let answered = state.withLock { state -> Bool in
                if (state.line?.refreshed ?? 0) >= event { return true }
                state.waiters.append(Waiter(id: id, event: event, continuation: continuation))
                return false
            }
            if answered {
                continuation.resume(returning: true)
                return
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1e9))
                let waiter = self.state.withLock { state -> Waiter? in
                    guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return state.waiters.remove(at: index)
                }
                waiter?.continuation.resume(returning: false)
            }
        }
    }

    /// The end of the stream: the socket goes, and every refresh waiting
    /// gets its answer (none).
    public func stop() {
        server.stop()
        let waiters = state.withLock { state -> [Waiter] in
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.continuation.resume(returning: false) }
    }

    static func encode(_ state: ServerFleetState) -> Data {
        (try? FleetSnapshot.encoder(pretty: false).encode(state)) ?? SnapshotFailure(error: "could not encode the fleet").line.dropLast()
    }
}

// MARK: - The server's own reading

extension FleetReading {
    /// A round of this host's agent, as fleetbar reads its own host: the
    /// same disks and interfaces as FleetBar shows for it.
    public init(round: AgentRound, date: Date) {
        func load(_ index: Int) -> Double {
            index < round.load.count ? (round.load[index] * 100).rounded() / 100 : 0
        }
        let memory = round.memory
        let available = memory.parts.first { $0.kind == "available" }.map(\.bytes).flatMap { $0 >= 0 ? min($0, memory.total) : nil }
            ?? max(0, memory.total - memory.used)
        let pressure: String? = switch memory.pressure {
        case 1: "normal"
        case 2: "warning"
        case 4: "critical"
        default: nil
        }
        let disks = FleetFilters.shownDisks(round.disks.map { ($0.mount, $0.size) }).map { round.disks[$0] }
        let physical = round.interfaces.filter { FleetFilters.isPhysical($0.device) }
        let processes = round.processes
        self.init(
            kernel: round.kernel,
            release: round.release,
            date: date,
            cpuPercent: round.cpu ?? 0,
            cpuUser: round.cpuParts?.user,
            cpuSystem: round.cpuParts?.system,
            cpuIOWait: round.cpuParts?.ioWait,
            logicalCores: round.cores,
            coreKinds: round.levels.map { FleetSnapshot.CoreKindCount(kind: $0.kind, count: $0.cores) },
            load1: load(0),
            load5: load(1),
            load15: load(2),
            memoryTotalBytes: memory.total,
            memoryUsedBytes: memory.used,
            memoryAvailableBytes: available,
            swapUsedBytes: memory.swapUsed,
            swapTotalBytes: memory.swapTotal,
            pressure: pressure,
            disks: disks.map { FleetSnapshot.Disk(mount: $0.mount, totalBytes: Snap.bytes($0.size), freeBytes: Snap.bytes($0.free)) },
            receiveBytesPerSecond: round.interfaces.isEmpty ? nil : physical.reduce(0) { $0 + $1.receive },
            transmitBytesPerSecond: round.interfaces.isEmpty ? nil : physical.reduce(0) { $0 + $1.transmit },
            gpuPercent: round.gpus.compactMap(\.utilization).max(),
            processes: processes.map { listed in
                listed.byCPU.prefix(15).map { FleetSnapshot.Process(pid: $0.pid, name: $0.name, user: $0.user, cpuPercent: $0.cpu, rssBytes: $0.resident.map(Snap.bytes)) }
            },
            processScope: processes.map { $0.allUsers ? .all : .user }
        )
    }

    /// This host now: two rounds of its agent's reader `interval` seconds
    /// apart (the first only sets the counters CPU and network rates are
    /// taken against); nil when its statistics cannot be read.
    public static func current(from source: any AgentRoundSource, processes: Bool, interval: Double = 0.1) async -> FleetReading? {
        let probes: Set<AgentRequest.Probe> = processes ? [.processes] : []
        _ = await source.round(AgentRequest(id: 1, detail: false, probes: probes))
        try? await Task.sleep(nanoseconds: UInt64(interval * 1e9))
        guard let round = await source.round(AgentRequest(id: 2, detail: false, probes: probes)), !round.baseline else { return nil }
        return FleetReading(round: round, date: Date())
    }
}

// MARK: - The CLI's side

/// fleetbar's answers on a server: the stream's snapshot for the other
/// hosts, this host's own reading for itself.
public struct ServerBackend: FleetBackend {
    public var socketPath: String
    public var home: String
    /// `uname -n`: this host's name until the Mac has said its FleetBar
    /// name.
    public var hostname: String
    public var stdoutIsTerminal: Bool
    public var environment: [String: String]
    /// This host now; nil when its statistics cannot be read.
    public var readSelf: @Sendable (_ processes: Bool) async -> FleetReading?
    /// How long to wait for the stream's socket.
    public var timeout: Double = 3
    /// How long a --refresh waits for the Mac's answer.
    public var refreshTimeout: Double = SnapshotRequest.defaultTimeout
    public var now: @Sendable () -> Date = { Date() }

    public init(
        socketPath: String = ServerPaths.socket(),
        home: String = FleetSystem.home,
        hostname: String = FleetSystem.hostname,
        stdoutIsTerminal: Bool = FleetSystem.isTerminal(1),
        environment: [String: String] = FleetSystem.environment,
        readSelf: @escaping @Sendable (_ processes: Bool) async -> FleetReading?
    ) {
        self.socketPath = socketPath
        self.home = home
        self.hostname = hostname
        self.stdoutIsTerminal = stdoutIsTerminal
        self.environment = environment
        self.readSelf = readSelf
    }

    /// What the answer says when the Mac is not there: the other hosts
    /// come only from it.
    static let notConnectedHint = "The owner's Mac is not connected; only this host's readings are current. Ask again once FleetBar on the Mac is running and connected."

    static func notConnected(_ detail: String = "The owner's Mac is not connected, so no other host's readings are known here.") -> FleetFailure {
        FleetFailure(.unavailable, "MAC_NOT_CONNECTED", detail, retryable: true, retryAfterMs: FleetCLI.retryAfterNoFit, hint: notConnectedHint)
    }

    /// What the stream's socket said.
    enum Link {
        case stream(ServerFleetState)
        /// No stream runs: the Mac is not connected.
        case none
        case failed(FleetFailure)
    }

    func ask(_ request: SnapshotRequest, wait: Double = 0) -> Link {
        switch SnapshotClient.send(request, to: socketPath, timeout: timeout + wait) {
        case let .success(data):
            if let state = try? FleetSnapshot.decoder.decode(ServerFleetState.self, from: data) { return .stream(state) }
            if let failure = try? FleetSnapshot.decoder.decode(SnapshotFailure.self, from: data) {
                return .failed(FleetFailure(.generalError, "APP_REFUSED", "This host's fleetbar-agent refused the request: \(failure.error).", hint: "Run `\(FleetCLI.tool) doctor`."))
            }
            return .failed(FleetFailure(.generalError, "APP_ANSWER_UNREADABLE", "This host's fleetbar-agent gave an answer fleetbar cannot read.", hint: "FleetBar on the Mac installs a matching agent when it next connects."))
        case .failure(.notRunning):
            return .none
        case .failure(.timedOut):
            return .failed(FleetFailure(.timeout, "APP_TIMEOUT", "This host's fleetbar-agent did not answer within \(Int(timeout + wait)) s.", retryable: true, retryAfterMs: 5_000, hint: "Try again; run `\(FleetCLI.tool) doctor` if it repeats."))
        case let .failure(.failed(reason)):
            return .failed(FleetFailure(.unavailable, "APP_UNREACHABLE", "This host's fleetbar-agent socket could not be reached (\(reason)).", retryable: true, retryAfterMs: 5_000, hint: "Run `\(FleetCLI.tool) doctor`."))
        }
    }

    /// The names a command may use: the fleet's, with this host's
    /// hostname naming it too.
    func known(_ state: ServerFleetState) -> [FleetKnownHost]? {
        guard let line = state.line else { return nil }
        var known = line.hosts.map { FleetKnownHost(name: $0.name, ssh: $0.name == line.you ? hostname : nil) }
        if !known.contains(where: { $0.name == line.you }) { known.append(FleetKnownHost(name: line.you, ssh: hostname)) }
        return known
    }

    public func check(names: [String]) async -> FleetFailure? {
        guard !names.isEmpty else { return nil }
        let link = ask(SnapshotRequest(request: .snapshot))
        if case let .failed(failure) = link { return failure }
        if case let .stream(state) = link, let known = known(state) {
            return FleetCLI.notFound(names, known: known)
        }
        // Without the Mac only this host is known, by its hostname.
        let others = names.filter { $0 != hostname }
        return others.isEmpty ? nil : Self.notConnected("The owner's Mac is not connected, so \(others.map { "\"\($0)\"" }.joined(separator: ", ")) cannot be read from here.")
    }

    public func snapshot(names: [String], processes: Bool, refresh: Bool, maxAge: Double) async -> Swift.Result<(FleetSnapshot, [FleetWarning]), FleetFailure> {
        let request = SnapshotRequest(request: refresh ? .refresh : .snapshot, hosts: names.isEmpty ? nil : names, timeout: refresh ? refreshTimeout : nil)
        var warnings: [FleetWarning] = []
        var state: ServerFleetState?
        switch ask(request, wait: refresh ? refreshTimeout : 0) {
        case let .failed(failure):
            return .failure(failure)
        case .none:
            if refresh { return .failure(Self.notConnected("The owner's Mac is not connected, so it cannot be asked to read the hosts now.")) }
            warnings.append(FleetWarning(code: "MAC_NOT_CONNECTED", message: "The other hosts are unavailable here: their readings come from the owner's Mac.", hint: Self.notConnectedHint))
        case let .stream(current):
            if !current.macIsReporting {
                let silent = current.receivedSecondsAgo.map { "for \(FleetCLI.age($0))" } ?? "yet"
                if refresh { return .failure(Self.notConnected("The owner's Mac has sent nothing \(silent) (asleep or away), so it cannot be asked to read the hosts now.")) }
                warnings.append(FleetWarning(code: "MAC_NOT_CONNECTED", message: "The owner's Mac has sent nothing \(silent); other hosts' readings are as it last sent them.", hint: Self.notConnectedHint))
            } else if refresh, current.refreshed != true {
                warnings.append(FleetWarning(code: "REFRESH_INCOMPLETE", message: "The owner's Mac did not answer the refresh in time; other hosts' readings are as it last sent them."))
            }
            state = current
        }
        let line = state?.line
        let selfName = line?.you ?? hostname
        let generated = now()
        var hosts: [FleetSnapshot.Host] = []
        var fresh: FleetSnapshot.Host?
        if let reading = await readSelf(processes) {
            fresh = FleetSnapshot.Host(name: selfName, ssh: nil, isLocal: false, reading: reading, consecutiveFailures: 0, source: .here, now: generated, maxAge: maxAge, processes: processes)
        } else {
            warnings.append(FleetWarning(code: "SELF_UNREADABLE", message: "This host's own statistics could not be read; its entry is as the owner's Mac last sent it."))
        }
        if let line, let state {
            for entry in line.hosts {
                if entry.name == line.you, let fresh {
                    hosts.append(fresh)
                } else {
                    hosts.append(Self.host(entry, state: state, maxAge: maxAge))
                }
            }
            if !line.hosts.contains(where: { $0.name == line.you }), let fresh { hosts.append(fresh) }
        } else if let fresh {
            hosts = [fresh]
        } else {
            return .failure(FleetFailure(.unavailable, "SELF_UNREADABLE", "This host's statistics could not be read, and the owner's Mac is not connected.", hint: "Check that /proc is readable (Linux), then try again."))
        }
        if !names.isEmpty {
            hosts = hosts.filter { host in names.contains(host.name) || (host.source == .here && names.contains(hostname)) }
        }
        let snapshot = FleetSnapshot(generatedAt: generated, appRunning: state?.macIsReporting ?? false, maxAgeSeconds: maxAge, appVersion: line?.appVersion, hosts: hosts)
        return .success((FleetCLI.restaled(snapshot, maxAge: maxAge), warnings))
    }

    /// Another host's entry from the Mac's line.
    static func host(_ entry: FleetLine.Host, state: ServerFleetState, maxAge: Double) -> FleetSnapshot.Host {
        let age = state.age(of: entry)
        return FleetSnapshot.Host(
            name: entry.name,
            ssh: nil,
            kind: entry.kind,
            release: nil,
            reachable: entry.reachable,
            consecutiveFailures: entry.reachable ? 0 : 1,
            source: .fleet,
            sampledAt: entry.sampledAt,
            ageSeconds: age.map { Snap.round($0, 1) },
            stale: age.map { $0 > maxAge } ?? true,
            cpu: entry.cpu,
            cores: entry.cores,
            load: entry.load,
            memory: entry.memory.map { FleetSnapshot.Memory(totalBytes: $0.totalBytes, usedBytes: nil, availableBytes: $0.availableBytes, swapUsedBytes: $0.swapUsedBytes, swapTotalBytes: $0.swapTotalBytes, pressure: $0.pressure) },
            disks: entry.disks,
            network: entry.network,
            gpu: nil,
            processes: nil,
            processScope: nil,
            headroom: entry.headroom,
            agent: nil
        )
    }

    public func hosts() async -> Swift.Result<(HostsData, [FleetWarning]), FleetFailure> {
        let (kernel, _) = FleetSystem.machine
        let ownKind: FleetSnapshot.Kind? = kernel == "Linux" ? .linux : (kernel == "Darwin" ? .macos : nil)
        switch ask(SnapshotRequest(request: .snapshot)) {
        case let .failed(failure):
            return .failure(failure)
        case let .stream(state) where state.line != nil:
            let line = state.line!
            var hosts = line.hosts.map { entry in
                entry.name == line.you
                    ? HostsData.Host(name: entry.name, kind: ownKind ?? entry.kind, source: .here, reachable: true)
                    : HostsData.Host(name: entry.name, kind: entry.kind, source: .fleet, reachable: entry.reachable)
            }
            if !line.hosts.contains(where: { $0.name == line.you }) {
                hosts.append(HostsData.Host(name: line.you, kind: ownKind, source: .here, reachable: true))
            }
            let warnings = state.macIsReporting ? [] : [FleetWarning(code: "MAC_NOT_CONNECTED", message: "The owner's Mac has sent nothing for a while; the list is as it last sent it.", hint: Self.notConnectedHint)]
            return .success((HostsData(appRunning: state.macIsReporting, hosts: hosts), warnings))
        default:
            let warning = FleetWarning(code: "MAC_NOT_CONNECTED", message: "Only this host is known here: the others' names come from the owner's Mac.", hint: Self.notConnectedHint)
            return .success((HostsData(appRunning: false, hosts: [HostsData.Host(name: hostname, kind: ownKind, source: .here, reachable: true)]), [warning]))
        }
    }

    /// The recorder here: its own answer, or whether its service file is
    /// in place; nil when FleetBar has installed none.
    static func recorder(home: String) -> FleetSnapshot.Agent.Recorder? {
        if let status = RecorderClient.ask(.status, path: RecorderPaths.socket(home: home), timeout: 2) {
            let now = Date()
            return FleetSnapshot.Agent.Recorder(running: status, checked: now, now: now)
        }
        let platform: RecorderUnit.Platform = FleetSystem.isDarwin ? .darwin : .linux
        var info = stat()
        return stat(home + "/" + RecorderUnit.path(platform), &info) == 0 ? FleetSnapshot.Agent.Recorder(state: "stopped") : nil
    }

    public func doctor(maxAge: Double) async -> DoctorData {
        var problems: [DoctorData.Problem] = []
        var state: ServerFleetState?
        switch ask(SnapshotRequest(request: .snapshot)) {
        case let .failed(failure):
            problems.append(.init(code: failure.code, severity: "error", message: failure.message, hint: failure.hint))
        case .none:
            break
        case let .stream(current):
            state = current
        }
        let line = state?.line
        let connected = state?.macIsReporting ?? false
        if !connected, problems.isEmpty {
            let message = switch (state, line) {
            case (nil, _): "The owner's Mac is not connected: no fleetbar-agent stream runs on this host."
            case (_, nil): "The owner's Mac has not sent a snapshot yet."
            default: "The owner's Mac has sent nothing for \(FleetCLI.age(state?.receivedSecondsAgo)) (asleep or away)."
            }
            problems.append(.init(code: "MAC_NOT_CONNECTED", severity: "error", message: message, hint: Self.notConnectedHint))
        }
        let (kernel, _) = FleetSystem.machine
        let ownKind: FleetSnapshot.Kind? = kernel == "Linux" ? .linux : (kernel == "Darwin" ? .macos : nil)
        var hosts: [DoctorData.Host] = []
        if let line, let state {
            for entry in line.hosts {
                if entry.name == line.you {
                    hosts.append(.init(name: entry.name, kind: ownKind ?? entry.kind, reachable: true, stale: false, ageSeconds: 0, source: .here))
                    continue
                }
                let age = state.age(of: entry)
                let stale = age.map { $0 > maxAge } ?? true
                hosts.append(.init(name: entry.name, kind: entry.kind, reachable: entry.reachable, stale: stale, ageSeconds: age.map { Snap.round($0, 1) }, source: .fleet))
                guard connected else { continue }
                if !entry.reachable {
                    problems.append(.init(code: "HOST_UNREACHABLE", severity: "error", message: "\(entry.name) did not answer the owner's Mac's latest round.", hint: "FleetBar on the Mac keeps trying."))
                } else if stale {
                    problems.append(.init(code: "HOST_STALE", severity: "error", message: "\(entry.name)'s reading is older than \(Int(maxAge)) s.", hint: "Run `\(FleetCLI.tool) status --host \"\(entry.name)\" --refresh`."))
                }
            }
        } else {
            hosts.append(.init(name: hostname, kind: ownKind, reachable: true, stale: false, ageSeconds: 0, source: .here))
        }
        if let version = line?.appVersion, version != FleetBarVersion.current {
            problems.append(.init(code: "APP_VERSION_MISMATCH", severity: "warning", message: "FleetBar on the Mac is version \(version) and this host's fleetbar \(FleetBarVersion.current).", hint: "FleetBar installs its own agent here when it next connects."))
        }
        let cliPath = ServerPaths.cli(home: home)
        let cliDirectory = FleetSystem.directory(of: cliPath)
        let linked = FleetSystem.isExecutable(cliPath)
        let onPath = FleetCLI.isOnPath(cliDirectory, environment: environment)
        if !linked {
            problems.append(.init(code: "CLI_NOT_INSTALLED", severity: "warning", message: "\(cliPath) is missing.", hint: "FleetBar on the Mac links it to fleetbar-agent when its setting サーバーのエージェントにも fleetbar を使わせる is on."))
        } else if !onPath {
            problems.append(.init(code: "CLI_NOT_ON_PATH", severity: "warning", message: "\(cliDirectory) is not on PATH in this shell (non-interactive ssh shells usually leave it out).", hint: "Call \(cliPath) by its full path."))
        }
        let skills = ServerPaths.skillFolders.map { folder in
            DoctorData.Server.Skill(path: home + "/" + folder, version: SkillVersion.installed(at: home + "/" + folder))
        }
        for skill in skills where skill.version == nil {
            problems.append(.init(code: "SKILL_NOT_INSTALLED", severity: "warning", message: "\(skill.path) has no fleetbar skill.", hint: "FleetBar on the Mac installs it when it next connects with the setting on."))
        }
        let recorder = Self.recorder(home: home)
        if recorder?.state == "stopped" {
            problems.append(.init(code: "RECORDER_NOT_RUNNING", severity: "warning", message: "The recorder's service is installed but does not answer on \(RecorderPaths.socket(home: home)).", hint: "FleetBar on the Mac starts it when it next connects; `systemctl --user status \(RecorderUnit.linuxName)` or `launchctl print gui/$(id -u)/\(RecorderUnit.darwinLabel)` says why it stopped."))
        }
        let errors = problems.filter { $0.severity == "error" }
        return DoctorData(
            healthy: errors.isEmpty,
            app: .init(running: connected, socketPath: socketPath, version: line?.appVersion),
            cli: .init(version: FleetBarVersion.current, installedPath: cliPath, linked: linked, onPath: onPath),
            agentVersion: AgentProtocol.version,
            hosts: hosts,
            problems: problems,
            server: .init(name: line?.you ?? hostname, connected: connected, snapshotAgeSeconds: state?.receivedSecondsAgo.map { Snap.round($0, 1) }, intervalSeconds: line?.intervalSeconds, skills: skills, recorder: recorder)
        )
    }
}
