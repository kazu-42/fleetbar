import Darwin
import FleetBarAgentKit
import Foundation

// `fleetbar`: the CLI agents use to decide where to run work. It follows
// the CLI Agent Spec's Level 1 (https://cli-agent-spec.github.io):
//
// - stdout carries data only; prose, warnings and errors' one-line message
//   go to stderr. Nothing prompts or pages.
// - JSON is selected when stdout is not a terminal (or CI or NO_COLOR is
//   set); `--format json|table` (or `--json`) chooses.
// - In JSON every call prints one envelope: ok, data, error, warnings and
//   meta (tool, version, schemaVersion, command, exitCode, durationMs).
// - Exit codes come from the spec's table (`FleetExit`); errors carry a
//   stable code, a sentence, retryable, retryAfterMs and a hint.
// - `--help`, `--version` and `--schema` describe the tool without touching
//   anything; in JSON mode help goes to stderr with a stub on stdout.
//
// Keys are camelCase, as the rest of FleetBar's JSON (the spec's examples
// are snake_case).

/// The exit codes fleetbar uses, from the CLI Agent Spec's table.
public enum FleetExit: Int32, CaseIterable, Sendable {
    case success = 0
    case generalError = 1
    case argError = 2
    case precondition = 4
    case notFound = 5
    case timeout = 10
    case unavailable = 12

    public var name: String {
        switch self {
        case .success: "SUCCESS"
        case .generalError: "GENERAL_ERROR"
        case .argError: "ARG_ERROR"
        case .precondition: "PRECONDITION"
        case .notFound: "NOT_FOUND"
        case .timeout: "TIMEOUT"
        case .unavailable: "UNAVAILABLE"
        }
    }
}

/// Why a call failed, as the envelope's `error`.
public struct FleetFailure: Error, Sendable, Equatable {
    public var exit: FleetExit
    /// Stable, `[A-Z][A-Z0-9_]+`.
    public var code: String
    /// A complete sentence.
    public var message: String
    public var retryable: Bool
    public var retryAfterMs: Int?
    /// What to do about it.
    public var hint: String?

    public init(_ exit: FleetExit, _ code: String, _ message: String, retryable: Bool = false, retryAfterMs: Int? = nil, hint: String? = nil) {
        self.exit = exit
        self.code = code
        self.message = message
        self.retryable = retryable
        self.retryAfterMs = retryAfterMs
        self.hint = hint
    }

    static func argument(_ code: String, _ message: String, hint: String) -> FleetFailure {
        FleetFailure(.argError, code, message, hint: hint)
    }
}

/// Something the caller should know that did not stop the call.
public struct FleetWarning: Codable, Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// What one call prints and returns.
public struct CLIOutput: Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var status: Int32

    public init(stdout: String = "", stderr: String = "", status: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

public enum FleetCommand: String, CaseIterable, Sendable {
    case status
    case pick
    case hosts
    case doctor
}

public enum FleetFormat: String, Sendable {
    case json
    case table
}

/// `fleetbar status`'s options.
public struct StatusOptions: Sendable, Equatable {
    /// Names or ssh destinations; empty for every host.
    public var hosts: [String] = []
    public var processes = false
    public var refresh = false
    public var maxAge = FleetSnapshot.defaultMaxAge

    public init(hosts: [String] = [], processes: Bool = false, refresh: Bool = false, maxAge: Double = FleetSnapshot.defaultMaxAge) {
        self.hosts = hosts
        self.processes = processes
        self.refresh = refresh
        self.maxAge = maxAge
    }
}

/// `fleetbar pick`'s options.
public struct PickOptions: Sendable, Equatable {
    public var requirements = PlacementRequirements()
    public var refresh = false
    public var maxAge = FleetSnapshot.defaultMaxAge

    public init(requirements: PlacementRequirements = PlacementRequirements(), refresh: Bool = false, maxAge: Double = FleetSnapshot.defaultMaxAge) {
        self.requirements = requirements
        self.refresh = refresh
        self.maxAge = maxAge
    }
}

/// What a command line asks for.
public enum FleetInvocation: Sendable, Equatable {
    case help(FleetCommand?)
    case version
    case schema(FleetCommand?)
    case status(StatusOptions)
    case pick(PickOptions)
    case hosts
    case doctor(maxAge: Double)
}

/// A parsed command line: what it asks for and the format it chose.
public struct FleetCall: Sendable, Equatable {
    public var invocation: FleetInvocation
    /// nil: chosen from the terminal.
    public var format: FleetFormat?

    public init(_ invocation: FleetInvocation, format: FleetFormat? = nil) {
        self.invocation = invocation
        self.format = format
    }
}

public enum FleetCLI {
    /// Where the call runs: the app's socket, hosts.json, the one-off
    /// sampling and the terminal, so the tests can give their own.
    public struct Context: Sendable {
        public var socketPath: String
        /// The hosts of hosts.json.
        public var hosts: @Sendable () throws -> [HostEntry]
        /// One sampling of the hosts given, for when the app is not running.
        public var oneshot: @Sendable (_ hosts: [HostEntry], _ processes: Bool, _ maxAge: Double) async -> FleetSnapshot
        public var stdoutIsTerminal: Bool
        public var environment: [String: String]
        /// Where `scripts/install-cli.sh` links fleetbar.
        public var installedPath: String
        /// How long to wait for a snapshot, and for a refresh on top of
        /// the app's own limit.
        public var snapshotTimeout: Double = 3

        public init(
            socketPath: String = SnapshotSocket.defaultPath,
            hosts: @escaping @Sendable () throws -> [HostEntry],
            oneshot: @escaping @Sendable (_ hosts: [HostEntry], _ processes: Bool, _ maxAge: Double) async -> FleetSnapshot,
            stdoutIsTerminal: Bool = isatty(1) == 1,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            installedPath: String = NSHomeDirectory() + "/.local/bin/fleetbar"
        ) {
            self.socketPath = socketPath
            self.hosts = hosts
            self.oneshot = oneshot
            self.stdoutIsTerminal = stdoutIsTerminal
            self.environment = environment
            self.installedPath = installedPath
        }

        /// The running app over its socket, or one sampling of the CLI's
        /// own (MachineStatus over ssh, as the app reads a server without
        /// its agent) when the app is not running.
        public static var standard: Context {
            Context(
                hosts: { try HostStore().load() },
                oneshot: { hosts, processes, maxAge in
                    let controlDirectory = CommandRunner.prepareControlDirectory()
                    let results = await OneshotSampler.sample(hosts) { host in
                        HostSamplers.make(for: host, controlDirectory: controlDirectory)
                    }
                    return OneshotSampler.snapshot(hosts, results: results, now: Date(), maxAge: maxAge, processes: processes)
                }
            )
        }

        /// JSON unless stdout is a terminal, and always when CI or NO_COLOR
        /// is set (CLI Agent Spec REQ-F-003).
        func format(_ chosen: FleetFormat?) -> FleetFormat {
            if let chosen { return chosen }
            let ci = environment["CI"].map { !$0.isEmpty } ?? false
            return !stdoutIsTerminal || ci || environment["NO_COLOR"] != nil ? .json : .table
        }
    }

    public static let tool = "fleetbar"
    /// A pick that finds no host is worth trying again after the hosts'
    /// next reading: the app reads them every 30 s while its popover is
    /// closed.
    static let retryAfterNoFit = 30_000

    // MARK: - Running a command line

    public static func run(_ arguments: [String], context: Context) async -> CLIOutput {
        let started = ContinuousClock.now
        let call: FleetCall
        switch parse(arguments) {
        case let .success(parsed):
            call = parsed
        case let .failure(failure):
            // Before anything ran: the format flags may not even be read.
            let format = context.format(formatHint(arguments))
            return finish(nil, command: commandHint(arguments), format: format, result: .failure(failure), warnings: [], started: started)
        }
        let format = context.format(call.format)
        switch call.invocation {
        case let .help(command):
            return help(command, format: format, started: started)
        case .version:
            if format == .table {
                return CLIOutput(stdout: "\(tool) \(FleetBarVersion.current)\n", status: 0)
            }
            let data = VersionData(tool: tool, version: FleetBarVersion.current, schemaVersion: FleetSnapshot.schemaVersion, agentVersion: AgentProtocol.version)
            return finish(AnyEncodable(data), command: nil, format: .json, result: .success, warnings: [], started: started)
        case let .schema(command):
            let data: AnyEncodable = command.map { AnyEncodable(FleetManifest.entry(for: $0)) } ?? AnyEncodable(FleetManifest.manifest)
            return finish(data, command: command, format: .json, result: .success, warnings: [], started: started, pretty: format == .table)
        case let .status(options):
            let outcome = await status(options, context: context)
            return finish(outcome, command: .status, format: format, started: started)
        case let .pick(options):
            let outcome = await pick(options, context: context)
            return finish(outcome, command: .pick, format: format, started: started)
        case .hosts:
            let outcome = await hosts(context: context)
            return finish(outcome, command: .hosts, format: format, started: started)
        case let .doctor(maxAge):
            let outcome = await doctor(maxAge: maxAge, context: context)
            return finish(outcome, command: .doctor, format: format, started: started)
        }
    }

    /// A command's result: its data (also on failure, when there is some
    /// to show), the failure if any, warnings, and its text for a person.
    struct Outcome {
        var data: AnyEncodable?
        var failure: FleetFailure?
        var warnings: [FleetWarning] = []
        var text: String = ""
    }

    enum Result {
        case success
        case failure(FleetFailure)
    }

    static func finish(_ outcome: Outcome, command: FleetCommand, format: FleetFormat, started: ContinuousClock.Instant) -> CLIOutput {
        var output = finish(outcome.data, command: command, format: format, result: outcome.failure.map(Result.failure) ?? .success, warnings: outcome.warnings, started: started)
        if format == .table {
            output.stdout = outcome.text
        }
        return output
    }

    /// The envelope (or, for a person, the text the caller sets), the
    /// stderr lines and the exit status.
    static func finish(_ data: AnyEncodable?, command: FleetCommand?, format: FleetFormat, result: Result, warnings: [FleetWarning], started: ContinuousClock.Instant, pretty: Bool = false) -> CLIOutput {
        var stderr = warnings.map { "\(tool): warning: \($0.message)\n" }.joined()
        var failure: FleetFailure?
        if case let .failure(value) = result {
            failure = value
            stderr += "\(tool): \(value.message)" + (value.hint.map { " Hint: \($0)" } ?? "") + "\n"
        }
        let exit = failure?.exit ?? .success
        guard format == .json else {
            return CLIOutput(stdout: "", stderr: stderr, status: exit.rawValue)
        }
        let envelope = Envelope(
            ok: failure == nil,
            data: data,
            error: failure.map(Envelope.ErrorBody.init),
            warnings: warnings,
            meta: Envelope.Meta(command: command, exitCode: exit.rawValue, durationMs: milliseconds(since: started))
        )
        return CLIOutput(stdout: encode(envelope, pretty: pretty), stderr: stderr, status: exit.rawValue)
    }

    static func milliseconds(since started: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - started
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    static func encode(_ value: some Encodable, pretty: Bool) -> String {
        let data = (try? FleetSnapshot.encoder(pretty: pretty).encode(value)) ?? Data(#"{"ok":false}"#.utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Help: on stdout for a terminal; in JSON mode on stderr, with a stub
    /// on stdout that points at `--schema` (REQ-F-048).
    static func help(_ command: FleetCommand?, format: FleetFormat, started: ContinuousClock.Instant) -> CLIOutput {
        let text = FleetHelp.text(for: command)
        guard format == .json else { return CLIOutput(stdout: text, status: 0) }
        var envelope = Envelope(ok: true, data: nil, error: nil, warnings: [], meta: Envelope.Meta(command: command, exitCode: 0, durationMs: milliseconds(since: started)))
        envelope.meta.help = true
        envelope.meta.schemaRef = command.map { "\(tool) \($0.rawValue) --schema" } ?? "\(tool) --schema"
        return CLIOutput(stdout: encode(envelope, pretty: false), stderr: text, status: 0)
    }

    // MARK: - status

    static func status(_ options: StatusOptions, context: Context) async -> Outcome {
        if let failure = unknownNames(options.hosts, context: context) { return Outcome(failure: failure) }
        let result = await snapshot(names: options.hosts, processes: options.processes, refresh: options.refresh, maxAge: options.maxAge, context: context)
        guard case let .success((snapshot, warnings)) = result else {
            if case let .failure(failure) = result { return Outcome(failure: failure) }
            return Outcome()
        }
        var outcome = Outcome(data: AnyEncodable(snapshot), warnings: warnings)
        outcome.text = table(snapshot) + (options.processes ? processTables(snapshot) : "")
        if !snapshot.hosts.isEmpty, snapshot.hosts.allSatisfy({ !$0.reachable }) {
            outcome.failure = FleetFailure(
                .unavailable, "ALL_HOSTS_UNREACHABLE", "No host answered its latest round.",
                retryable: true, retryAfterMs: retryAfterNoFit,
                hint: "Check the network and `ssh <host> true`, then `\(tool) status --refresh`."
            )
        }
        return outcome
    }

    // MARK: - pick

    static func pick(_ options: PickOptions, context: Context) async -> Outcome {
        let names = options.requirements.only + options.requirements.exclude
        if let failure = unknownNames(names, context: context) { return Outcome(failure: failure) }
        let result = await snapshot(names: [], processes: false, refresh: options.refresh, maxAge: options.maxAge, context: context)
        guard case let .success((snapshot, warnings)) = result else {
            if case let .failure(failure) = result { return Outcome(failure: failure) }
            return Outcome()
        }
        let placement = Placement.pick(snapshot, options.requirements)
        var outcome = Outcome(data: AnyEncodable(placement), warnings: warnings, text: describe(placement))
        guard placement.best == nil else { return outcome }
        let listed = placement.candidates.filter { !$0.reasons.contains(.excluded) && !$0.reasons.contains(.notListed) }
        if !listed.isEmpty, listed.allSatisfy({ $0.reasons.contains(.unreachable) }) {
            outcome.failure = FleetFailure(
                .unavailable, "ALL_HOSTS_UNREACHABLE", "No host to choose from answered its latest round.",
                retryable: true, retryAfterMs: retryAfterNoFit,
                hint: "Check the network and `ssh <host> true`, then `\(tool) pick --refresh`."
            )
        } else {
            // Only a host that answers can be refreshed into a fresh reading.
            let stale = listed.contains { $0.reasons.contains(.stale) && !$0.reasons.contains(.unreachable) }
            outcome.failure = FleetFailure(
                .precondition, "NO_HOST_FITS", "No host fits\(requirements(options.requirements)) right now.",
                retryable: true, retryAfterMs: retryAfterNoFit,
                hint: stale
                    ? "Some hosts' readings are stale: try `--refresh`, or a larger `--max-age`."
                    : "Wait and try again, ask for less, or run the work where `data.candidates[0]` has the most room."
            )
        }
        return outcome
    }

    // MARK: - hosts

    /// Discovery: the hosts of hosts.json, the names `--host` and `--only`
    /// take, with what the app knows of each.
    static func hosts(context: Context) async -> Outcome {
        let entries: [HostEntry]
        do {
            entries = try context.hosts()
        } catch {
            return Outcome(failure: hostsFileFailure(error))
        }
        var warnings: [FleetWarning] = []
        var known: [String: FleetSnapshot.Host] = [:]
        var running = false
        switch SnapshotClient.send(SnapshotRequest(request: .snapshot), to: context.socketPath, timeout: context.snapshotTimeout) {
        case let .success(data):
            if let snapshot = try? FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data) {
                running = true
                for host in snapshot.hosts { known[host.name] = host }
            } else {
                warnings.append(FleetWarning(code: "APP_ANSWER_UNREADABLE", message: "FleetBar's answer could not be read, so the hosts' kinds and sources are not known."))
            }
        case .failure(.notRunning):
            warnings.append(FleetWarning(code: "APP_NOT_RUNNING", message: "FleetBar is not running, so the hosts' kinds and sources are not known."))
        case .failure:
            warnings.append(FleetWarning(code: "APP_NOT_ANSWERING", message: "FleetBar did not answer, so the hosts' kinds and sources are not known."))
        }
        let hosts = entries.map { entry in
            let host = known[entry.name]
            return HostsData.Host(
                name: entry.name,
                ssh: entry.ssh,
                kind: host?.kind ?? (entry.isLocal ? .local : nil),
                source: host?.source,
                reachable: host?.reachable,
                agent: host?.agent
            )
        }
        let data = HostsData(appRunning: running, hosts: hosts)
        var rows = [["NAME", "SSH", "KIND", "SOURCE", "AGENT"]]
        for host in hosts {
            rows.append([host.name, host.ssh ?? "-", host.kind?.rawValue ?? "-", host.source?.rawValue ?? "-", host.agent.map { [$0.state, $0.version].compactMap(\.self).joined(separator: " ") } ?? "-"])
        }
        return Outcome(data: AnyEncodable(data), warnings: warnings, text: columns(rows, rightAligned: []))
    }

    // MARK: - doctor

    /// Everything an agent should know before relying on fleetbar, in one
    /// call: the app and its socket, the versions, each host's answer,
    /// freshness and agent, and the setup that is missing.
    static func doctor(maxAge: Double, context: Context) async -> Outcome {
        var problems: [DoctorData.Problem] = []
        var app = DoctorData.App(running: false, socketPath: context.socketPath, version: nil)
        var hosts: [DoctorData.Host] = []
        let entries: [HostEntry]
        do {
            entries = try context.hosts()
        } catch {
            entries = []
            let failure = hostsFileFailure(error)
            problems.append(.init(code: failure.code, severity: "error", message: failure.message, hint: failure.hint))
        }
        switch SnapshotClient.send(SnapshotRequest(request: .snapshot, maxAge: maxAge), to: context.socketPath, timeout: context.snapshotTimeout) {
        case let .success(data):
            if let snapshot = try? FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data) {
                app.running = true
                app.version = snapshot.appVersion
                if let version = snapshot.appVersion, version != FleetBarVersion.current {
                    problems.append(.init(code: "APP_VERSION_MISMATCH", severity: "warning", message: "The running app is version \(version) and this CLI \(FleetBarVersion.current).", hint: "Quit FleetBar and open the app this CLI came with."))
                }
                for host in snapshot.hosts {
                    hosts.append(.init(name: host.name, kind: host.kind, reachable: host.reachable, stale: host.stale, ageSeconds: host.ageSeconds, source: host.source, agent: host.agent))
                    if !host.reachable {
                        problems.append(.init(code: "HOST_UNREACHABLE", severity: "error", message: "\(host.name) did not answer its latest round.", hint: host.ssh.map { "Check `ssh \($0) true`; FleetBar keeps trying." } ?? "FleetBar keeps trying."))
                    } else if host.stale {
                        problems.append(.init(code: "HOST_STALE", severity: "error", message: "\(host.name)'s reading is older than \(Int(maxAge)) s.", hint: "Run `\(tool) status --host \"\(host.name)\" --refresh`."))
                    }
                    switch host.agent?.state {
                    case "failed":
                        problems.append(.init(code: "AGENT_FAILED", severity: "warning", message: "\(host.name)'s agent failed; FleetBar reads it with MachineStatus's commands meanwhile.", hint: "FleetBar's settings say why; it tries the agent again later."))
                    case "unsupported":
                        problems.append(.init(code: "AGENT_UNSUPPORTED", severity: "warning", message: "No FleetBar agent is built for \(host.name)'s platform; it is read with MachineStatus's commands.", hint: nil))
                    default:
                        break
                    }
                }
            } else {
                app.running = true
                problems.append(.init(code: "APP_ANSWER_UNREADABLE", severity: "error", message: "The app's answer could not be read.", hint: "Quit FleetBar and open the app this CLI came with."))
            }
        case .failure(.notRunning):
            problems.append(.init(code: "APP_NOT_RUNNING", severity: "error", message: "FleetBar is not running, so fleetbar samples every host itself on each call.", hint: "Open FleetBar.app (it starts at login when that is ticked in its settings)."))
            hosts = entries.map { .init(name: $0.name, kind: $0.isLocal ? .local : nil, reachable: nil, stale: nil, ageSeconds: nil, source: nil, agent: nil) }
        case .failure(.timedOut):
            app.running = true
            problems.append(.init(code: "APP_TIMEOUT", severity: "error", message: "FleetBar did not answer within \(Int(context.snapshotTimeout)) s.", hint: "Quit and reopen FleetBar if this repeats."))
        case let .failure(.failed(reason)):
            problems.append(.init(code: "APP_UNREACHABLE", severity: "error", message: "FleetBar's socket could not be reached (\(reason)).", hint: "Quit and reopen FleetBar."))
        }
        let cli = installedCLI(context: context)
        if !cli.linked {
            problems.append(.init(code: "CLI_NOT_INSTALLED", severity: "error", message: "\(cli.installedPath) is missing or broken.", hint: "Run scripts/install-cli.sh in FleetBar's repository."))
        } else if !cli.onPath {
            problems.append(.init(code: "CLI_NOT_ON_PATH", severity: "error", message: "\((cli.installedPath as NSString).deletingLastPathComponent) is not on PATH.", hint: "Add it to PATH in the shell's profile, or call fleetbar by its full path."))
        }
        let errors = problems.filter { $0.severity == "error" }
        let data = DoctorData(healthy: errors.isEmpty, app: app, cli: cli, agentVersion: AgentProtocol.version, hosts: hosts, problems: problems)
        var outcome = Outcome(data: AnyEncodable(data), text: doctorText(data))
        if let first = errors.first {
            let appDown = errors.contains { ["APP_NOT_RUNNING", "APP_TIMEOUT", "APP_UNREACHABLE"].contains($0.code) }
            let hostsOnly = errors.allSatisfy { $0.code.hasPrefix("HOST_") }
            outcome.failure = FleetFailure(
                appDown ? .unavailable : .precondition,
                first.code,
                errors.count == 1 ? first.message : "\(first.message) (\(errors.count - 1) more problem\(errors.count == 2 ? "" : "s") in data.problems)",
                retryable: hostsOnly,
                retryAfterMs: hostsOnly ? retryAfterNoFit : nil,
                hint: first.hint
            )
        }
        return outcome
    }

    static func installedCLI(context: Context) -> DoctorData.CLI {
        let path = context.installedPath
        let linked = FileManager.default.isExecutableFile(atPath: path)
        let directory = (path as NSString).deletingLastPathComponent
        let onPath = (context.environment["PATH"] ?? "").split(separator: ":").contains { String($0) == directory || String($0) == directory + "/" }
        return DoctorData.CLI(version: FleetBarVersion.current, installedPath: path, linked: linked, onPath: onPath)
    }

    static func hostsFileFailure(_ error: any Error) -> FleetFailure {
        FleetFailure(.generalError, "HOSTS_FILE_UNREADABLE", "hosts.json could not be read: \(error).", hint: "Fix ~/Library/Application Support/FleetBar/hosts.json, or remove it to start again with this Mac only.")
    }

    // MARK: - The snapshot

    /// The app's snapshot (after a refresh when asked, or when processes
    /// are, which the app keeps only while the popover is open), else one
    /// sampling of the CLI's own with a warning. A refresh that does not
    /// come back in time is a TIMEOUT.
    static func snapshot(names: [String], processes: Bool, refresh: Bool, maxAge: Double, context: Context) async -> Swift.Result<(FleetSnapshot, [FleetWarning]), FleetFailure> {
        let refreshing = refresh || processes
        let request = SnapshotRequest(
            request: refreshing ? .refresh : .snapshot,
            hosts: names.isEmpty ? nil : names,
            processes: processes ? true : nil,
            // --refresh samples every named host now (within the app's
            // limit of one round every few seconds per host).
            maxAge: refresh ? 0 : maxAge,
            timeout: refreshing ? SnapshotRequest.defaultTimeout : nil
        )
        let timeout = context.snapshotTimeout + (refreshing ? SnapshotRequest.defaultTimeout : 0)
        switch SnapshotClient.send(request, to: context.socketPath, timeout: timeout) {
        case let .success(data):
            if let snapshot = try? FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data) {
                var warnings: [FleetWarning] = []
                if refreshing {
                    let behind = snapshot.hosts.filter { ($0.ageSeconds ?? .infinity) > SnapshotRequest.defaultTimeout + RefreshPlan.minimumInterval }
                    if !behind.isEmpty {
                        warnings.append(FleetWarning(code: "REFRESH_INCOMPLETE", message: "\(behind.map(\.name).joined(separator: ", ")) did not finish a round in time; their readings are older."))
                    }
                }
                // The request's age decided what to sample; staleness is
                // judged against the caller's --max-age.
                return .success((restaled(snapshot, maxAge: maxAge), warnings))
            }
            if let failure = try? FleetSnapshot.decoder.decode(SnapshotFailure.self, from: data) {
                return .failure(FleetFailure(.generalError, "APP_REFUSED", "FleetBar refused the request: \(failure.error).", hint: "Run `\(tool) doctor`; quit and reopen FleetBar if it persists."))
            }
            return .failure(FleetFailure(.generalError, "APP_ANSWER_UNREADABLE", "FleetBar's answer could not be read.", hint: "Quit FleetBar and open the app this CLI came with."))
        case .failure(.timedOut):
            return .failure(FleetFailure(
                .timeout, "APP_TIMEOUT", "FleetBar did not answer within \(Int(timeout)) s.",
                retryable: true, retryAfterMs: 5_000,
                hint: "Run `\(tool) doctor`; try again without --refresh for the readings the app already has."
            ))
        case .failure(.notRunning):
            break
        case let .failure(.failed(reason)):
            return .failure(FleetFailure(.unavailable, "APP_UNREACHABLE", "FleetBar's socket could not be reached (\(reason)).", retryable: true, retryAfterMs: 5_000, hint: "Run `\(tool) doctor`."))
        }
        let hosts: [HostEntry]
        do {
            hosts = try context.hosts()
        } catch {
            return .failure(hostsFileFailure(error))
        }
        let chosen = names.isEmpty ? hosts : hosts.filter { host in names.contains { $0 == host.name || $0 == host.ssh } }
        let warning = FleetWarning(code: "APP_NOT_RUNNING", message: "FleetBar is not running; every host was sampled once by fleetbar itself (source oneshot).")
        return .success((await context.oneshot(chosen, processes, maxAge), [warning]))
    }

    /// NOT_FOUND for names that are no host of hosts.json.
    static func unknownNames(_ names: [String], context: Context) -> FleetFailure? {
        guard !names.isEmpty else { return nil }
        let hosts: [HostEntry]
        do {
            hosts = try context.hosts()
        } catch {
            return hostsFileFailure(error)
        }
        let unknown = names.filter { name in !hosts.contains { $0.name == name || $0.ssh == name } }
        guard !unknown.isEmpty else { return nil }
        return FleetFailure(
            .notFound, "HOST_NOT_FOUND",
            "No host is named \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")).",
            hint: "`\(tool) hosts` lists the names: \(hosts.map(\.name).joined(separator: ", "))."
        )
    }

    static func restaled(_ snapshot: FleetSnapshot, maxAge: Double) -> FleetSnapshot {
        var snapshot = snapshot
        snapshot.maxAgeSeconds = maxAge
        for index in snapshot.hosts.indices {
            let host = snapshot.hosts[index]
            snapshot.hosts[index].stale = host.sampledAt == nil || (host.ageSeconds ?? .infinity) > maxAge
        }
        return snapshot
    }

    // MARK: - Text for a person

    /// ok, busy, stale, unreachable or never answered.
    static func state(_ host: FleetSnapshot.Host) -> String {
        if host.sampledAt == nil { return host.consecutiveFailures > 0 ? "unreachable" : "no data yet" }
        if !host.reachable { return "unreachable" }
        if host.stale { return "stale" }
        return host.headroom?.busy == true ? "busy" : "ok"
    }

    static func age(_ seconds: Double?) -> String {
        guard let seconds else { return "-" }
        if seconds < 120 { return "\(Int(seconds.rounded()))s" }
        if seconds < 7200 { return "\(Int((seconds / 60).rounded()))m" }
        return "\(Int((seconds / 3600).rounded()))h"
    }

    static func table(_ snapshot: FleetSnapshot) -> String {
        var rows = [["HOST", "KIND", "SOURCE", "AGE", "CPU", "LOAD 1m/5m", "CORES", "FREE", "MEM AVAIL/TOTAL", "DISK FREE", "STATE"]]
        for host in snapshot.hosts {
            let disk = host.disks?.max(by: { $0.freeBytes < $1.freeBytes })
            rows.append([
                host.name,
                host.kind?.rawValue ?? "-",
                host.source.rawValue,
                age(host.ageSeconds),
                host.cpu.map { "\(Int($0.percent.rounded()))%" } ?? "-",
                host.load.map { String(format: "%.2f/%.2f", $0.one, $0.five) } ?? "-",
                host.cores.map { String($0.logical) } ?? "-",
                host.headroom?.freeCores.map { String(format: "%.1f", $0) } ?? "-",
                host.memory.map { "\(Format.bytes(Double($0.availableBytes)))/\(Format.bytes(Double($0.totalBytes)))" } ?? "-",
                disk.map { Format.bytes(Double($0.freeBytes)) } ?? "-",
                state(host),
            ])
        }
        return columns(rows, rightAligned: [4, 5, 6, 7, 8, 9])
    }

    static func processTables(_ snapshot: FleetSnapshot) -> String {
        var text = ""
        for host in snapshot.hosts {
            guard let processes = host.processes else {
                text += "\n\(host.name): no process list (\(host.reachable ? "the host was sampled a moment ago without one; ask again in a few seconds" : "unreachable"))\n"
                continue
            }
            let scope = host.processScope == .user ? "this user's processes" : "all users"
            text += "\n\(host.name) (\(scope))\n"
            if processes.isEmpty {
                text += "  none listed\n"
                continue
            }
            var rows = [["PID", "USER", "CPU%", "RSS", "NAME"]]
            for process in processes.prefix(10) {
                rows.append([String(process.pid), process.user, String(format: "%.1f", process.cpuPercent), process.rssBytes.map { Format.shortBytes(Double($0)) } ?? "-", process.name])
            }
            text += columns(rows, rightAligned: [0, 2, 3], indent: "  ")
        }
        return text
    }

    /// The pick and why, the others with their headroom, and the hosts not
    /// considered.
    static func describe(_ placement: PlacementResult) -> String {
        var text = ""
        let fitting = placement.candidates.filter(\.fits)
        let short = placement.candidates.filter { $0.considered && !$0.fits }
        let skipped = placement.candidates.filter { !$0.considered }
        if let best = placement.best {
            text += "best: \(best.name)\(best.ssh.map { " (ssh \($0))" } ?? " (this Mac)")\n"
            text += "  \(headroom(best))\n"
        } else {
            text += "no host fits\(requirements(placement.requirements))\n"
        }
        let others = fitting.dropFirst().map { ($0, "") } + short.map { ($0, "does not fit: " + shortfall($0, placement.requirements)) }
        if !others.isEmpty {
            text += "others:\n"
            for (candidate, note) in others {
                text += "  \(candidate.name): \(headroom(candidate))\(note.isEmpty ? "" : " — " + note)\n"
            }
        }
        if !skipped.isEmpty {
            text += "not considered:\n"
            for candidate in skipped {
                // A refresh cannot help a host that is not answering.
                let down = candidate.reasons.contains(.unreachable)
                text += "  \(candidate.name): \(candidate.reasons.map { down && $0 == .stale ? "stale" : reason($0) }.joined(separator: ", "))\n"
            }
        }
        return text
    }

    static func headroom(_ candidate: PlacementResult.Candidate) -> String {
        var parts: [String] = []
        if let free = candidate.headroom?.freeCores, let logical = candidate.logicalCores {
            parts.append(String(format: "%.1f free cores of %d", free, logical) + (candidate.loadFive.map { String(format: " (5-min load %.2f)", $0) } ?? ""))
        }
        if let memory = candidate.headroom?.availableMemoryBytes {
            parts.append("\(Format.bytes(Double(memory))) memory available")
        }
        if let disk = candidate.maxDiskFreeBytes {
            parts.append("\(Format.bytes(Double(disk))) free on \(candidate.maxDiskMount ?? "a disk")")
        }
        if candidate.headroom?.busy == true { parts.append("busy") }
        return parts.joined(separator: ", ")
    }

    static func requirements(_ requirements: PlacementRequirements) -> String {
        var parts: [String] = []
        if let cores = requirements.cores { parts.append(String(format: "%g free cores", cores)) }
        if let memory = requirements.memoryBytes { parts.append("\(Format.bytes(Double(memory))) memory") }
        if let disk = requirements.diskBytes { parts.append("\(Format.bytes(Double(disk))) disk") }
        return parts.isEmpty ? "" : " with " + parts.joined(separator: ", ")
    }

    static func shortfall(_ candidate: PlacementResult.Candidate, _ requirements: PlacementRequirements) -> String {
        candidate.reasons.map { reason -> String in
            switch reason {
            case .cores: String(format: "needs %g free cores", requirements.cores ?? 0)
            case .memory: "needs \(Format.bytes(Double(requirements.memoryBytes ?? 0))) memory"
            case .disk: "needs \(Format.bytes(Double(requirements.diskBytes ?? 0))) free on a disk"
            default: Self.reason(reason)
            }
        }.joined(separator: ", ")
    }

    static func reason(_ reason: PlacementResult.Reason) -> String {
        switch reason {
        case .excluded: "excluded"
        case .notListed: "not in --only"
        case .unreachable: "unreachable"
        case .stale: "stale (use --refresh or a larger --max-age)"
        case .cores: "too few free cores"
        case .memory: "too little available memory"
        case .disk: "too little free disk"
        }
    }

    static func doctorText(_ data: DoctorData) -> String {
        var text = data.healthy ? "healthy\n" : "problems found\n"
        text += "app: " + (data.app.running ? "running, version \(data.app.version ?? "?")" : "not running") + " (\(data.app.socketPath))\n"
        text += "cli: \(data.cli.version), \(data.cli.installedPath) \(data.cli.linked ? "installed" : "missing"), \(data.cli.onPath ? "on PATH" : "not on PATH")\n"
        text += "agents: this build installs \(data.agentVersion)\n"
        if !data.hosts.isEmpty {
            var rows = [["HOST", "KIND", "REACHABLE", "AGE", "SOURCE", "AGENT"]]
            for host in data.hosts {
                rows.append([
                    host.name, host.kind?.rawValue ?? "-",
                    host.reachable.map { $0 ? "yes" : "no" } ?? "-",
                    age(host.ageSeconds) + (host.stale == true ? " (stale)" : ""),
                    host.source?.rawValue ?? "-",
                    host.agent.map { [$0.state, $0.version].compactMap(\.self).joined(separator: " ") } ?? "-",
                ])
            }
            text += columns(rows, rightAligned: [], indent: "  ")
        }
        for problem in data.problems {
            text += "\(problem.severity): \(problem.message)" + (problem.hint.map { " Hint: \($0)" } ?? "") + "\n"
        }
        return text
    }

    /// Columns padded to their widest cell, two spaces apart.
    static func columns(_ rows: [[String]], rightAligned: Set<Int>, indent: String = "") -> String {
        let count = rows.map(\.count).max() ?? 0
        let widths = (0 ..< count).map { column in rows.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0 }
        return rows.map { row in
            indent + row.enumerated().map { index, cell in
                let padding = String(repeating: " ", count: max(0, widths[index] - cell.count))
                if index == row.count - 1, !rightAligned.contains(index) { return cell }
                return rightAligned.contains(index) ? padding + cell : cell + padding
            }.joined(separator: "  ")
        }.joined(separator: "\n") + "\n"
    }
}

// MARK: - Data of the other commands

/// `fleetbar hosts`'s data.
public struct HostsData: Codable, Sendable, Equatable {
    public var appRunning: Bool
    public var hosts: [Host]

    public struct Host: Codable, Sendable, Equatable {
        /// What `--host` and `--only` take (an ssh destination also does).
        public var name: String
        public var ssh: String?
        public var kind: FleetSnapshot.Kind?
        public var source: FleetSnapshot.Source?
        /// Absent while the app is not running.
        public var reachable: Bool?
        public var agent: FleetSnapshot.Agent?
    }
}

/// `fleetbar doctor`'s data.
public struct DoctorData: Codable, Sendable, Equatable {
    /// No problem of severity `error`.
    public var healthy: Bool
    public var app: App
    public var cli: CLI
    /// The agent version this build of FleetBar installs on servers.
    public var agentVersion: String
    public var hosts: [Host]
    public var problems: [Problem]

    public struct App: Codable, Sendable, Equatable {
        public var running: Bool
        public var socketPath: String
        public var version: String?
    }

    public struct CLI: Codable, Sendable, Equatable {
        public var version: String
        /// Where scripts/install-cli.sh links fleetbar.
        public var installedPath: String
        /// It exists and runs.
        public var linked: Bool
        /// Its directory is on PATH.
        public var onPath: Bool
    }

    public struct Host: Codable, Sendable, Equatable {
        public var name: String
        public var kind: FleetSnapshot.Kind?
        /// nil while the app is not running.
        public var reachable: Bool?
        public var stale: Bool?
        public var ageSeconds: Double?
        public var source: FleetSnapshot.Source?
        public var agent: FleetSnapshot.Agent?
    }

    public struct Problem: Codable, Sendable, Equatable {
        public var code: String
        /// `error` (the doctor fails) or `warning`.
        public var severity: String
        public var message: String
        public var hint: String?
    }
}

/// `fleetbar --version`'s data in JSON.
struct VersionData: Codable, Equatable {
    var tool: String
    var version: String
    var schemaVersion: Int
    var agentVersion: String
}

// MARK: - The envelope

/// Every JSON answer: all five keys, always (CLI Agent Spec REQ-F-004).
struct Envelope: Encodable {
    var ok: Bool
    var data: AnyEncodable?
    var error: ErrorBody?
    var warnings: [FleetWarning]
    var meta: Meta

    struct ErrorBody: Encodable {
        var code: String
        var message: String
        var retryable: Bool
        var retryAfterMs: Int?
        var hint: String?
        /// "validation" for ARG_ERROR: nothing ran.
        var phase: String?

        init(_ failure: FleetFailure) {
            code = failure.code
            message = failure.message
            retryable = failure.retryable
            retryAfterMs = failure.retryAfterMs
            hint = failure.hint
            phase = failure.exit == .argError ? "validation" : nil
        }
    }

    struct Meta: Encodable {
        var tool = FleetCLI.tool
        var version = FleetBarVersion.current
        var schemaVersion = FleetSnapshot.schemaVersion
        var command: String?
        var exitCode: Int32
        var durationMs: Int
        var help: Bool?
        var schemaRef: String?

        init(command: FleetCommand?, exitCode: Int32, durationMs: Int) {
            self.command = command?.rawValue
            self.exitCode = exitCode
            self.durationMs = durationMs
        }
    }

    enum CodingKeys: String, CodingKey {
        case ok, data, error, warnings, meta
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        if let data { try container.encode(data, forKey: .data) } else { try container.encodeNil(forKey: .data) }
        if let error { try container.encode(error, forKey: .error) } else { try container.encodeNil(forKey: .error) }
        try container.encode(warnings, forKey: .warnings)
        try container.encode(meta, forKey: .meta)
    }
}

/// Any encodable value, for the envelope's `data`.
struct AnyEncodable: Encodable {
    private let encodeValue: (any Encoder) throws -> Void

    init(_ value: some Encodable) {
        encodeValue = { try value.encode(to: $0) }
    }

    func encode(to encoder: any Encoder) throws {
        try encodeValue(encoder)
    }
}
