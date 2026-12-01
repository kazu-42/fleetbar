#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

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
//
// The commands are the same on every host; a `FleetBackend` says where the
// answers come from: on the Mac the running app (FleetBarCore's
// `FleetCLI.Context`), on a server the snapshot the Mac sends its agent and
// the server's own reading (`ServerBackend`).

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
    /// What to do about it, when there is something.
    public var hint: String?

    public init(code: String, message: String, hint: String? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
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

/// A host a command line may name.
public struct FleetKnownHost: Sendable, Equatable {
    public var name: String
    public var ssh: String?

    public init(name: String, ssh: String? = nil) {
        self.name = name
        self.ssh = ssh
    }
}

/// Where a call's answers come from.
public protocol FleetBackend: Sendable {
    var stdoutIsTerminal: Bool { get }
    var environment: [String: String] { get }
    /// nil when every name is a host the commands may report; otherwise
    /// why not: a name that is no host (NOT_FOUND), hosts.json unreadable,
    /// or, on a server whose Mac is not connected, any host but itself.
    func check(names: [String]) async -> FleetFailure?
    /// The snapshot of `names` (every host when empty), after a refresh
    /// when asked; staleness is judged against `maxAge`.
    func snapshot(names: [String], processes: Bool, refresh: Bool, maxAge: Double) async -> Result<(FleetSnapshot, [FleetWarning]), FleetFailure>
    /// `fleetbar hosts`'s data.
    func hosts() async -> Result<(HostsData, [FleetWarning]), FleetFailure>
    /// `fleetbar doctor`'s data; its problems decide the exit.
    func doctor(maxAge: Double) async -> DoctorData
}

extension FleetBackend {
    /// JSON unless stdout is a terminal, and always when CI or NO_COLOR
    /// is set (CLI Agent Spec REQ-F-003).
    public func format(_ chosen: FleetFormat?) -> FleetFormat {
        if let chosen { return chosen }
        let ci = environment["CI"].map { !$0.isEmpty } ?? false
        return !stdoutIsTerminal || ci || environment["NO_COLOR"] != nil ? .json : .table
    }
}

public enum FleetCLI {
    public static let tool = "fleetbar"
    /// A pick that finds no host is worth trying again after the hosts'
    /// next reading: the app reads them every 30 s while its popover is
    /// closed.
    public static let retryAfterNoFit = 30_000
    /// Problems that mean the source of the answers is not there at all:
    /// `doctor` exits UNAVAILABLE on them, PRECONDITION on the others.
    public static let unavailableProblems: Set<String> = ["APP_NOT_RUNNING", "APP_TIMEOUT", "APP_UNREACHABLE", "MAC_NOT_CONNECTED"]

    // MARK: - Running a command line

    public static func run(_ arguments: [String], backend: some FleetBackend) async -> CLIOutput {
        let started = ContinuousClock.now
        let call: FleetCall
        switch parse(arguments) {
        case let .success(parsed):
            call = parsed
        case let .failure(failure):
            // Before anything ran: the format flags may not even be read.
            let format = backend.format(formatHint(arguments))
            return finish(nil, command: commandHint(arguments), format: format, result: .failure(failure), warnings: [], started: started)
        }
        let format = backend.format(call.format)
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
            let outcome = await status(options, backend: backend)
            return finish(outcome, command: .status, format: format, started: started)
        case let .pick(options):
            let outcome = await pick(options, backend: backend)
            return finish(outcome, command: .pick, format: format, started: started)
        case .hosts:
            let outcome = await hosts(backend: backend)
            return finish(outcome, command: .hosts, format: format, started: started)
        case let .doctor(maxAge):
            let outcome = await doctor(maxAge: maxAge, backend: backend)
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
        var stderr = warnings.map { "\(tool): warning: \($0.message)" + ($0.hint.map { " Hint: \($0)" } ?? "") + "\n" }.joined()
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

    static func status(_ options: StatusOptions, backend: some FleetBackend) async -> Outcome {
        if let failure = await backend.check(names: options.hosts) { return Outcome(failure: failure) }
        let result = await backend.snapshot(names: options.hosts, processes: options.processes, refresh: options.refresh, maxAge: options.maxAge)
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

    static func pick(_ options: PickOptions, backend: some FleetBackend) async -> Outcome {
        let names = options.requirements.only + options.requirements.exclude
        if let failure = await backend.check(names: names) { return Outcome(failure: failure) }
        let result = await backend.snapshot(names: [], processes: false, refresh: options.refresh, maxAge: options.maxAge)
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

    /// Discovery: the names `--host` and `--only` take, with what is known
    /// of each.
    static func hosts(backend: some FleetBackend) async -> Outcome {
        switch await backend.hosts() {
        case let .failure(failure):
            return Outcome(failure: failure)
        case let .success((data, warnings)):
            var rows = [["NAME", "SSH", "KIND", "SOURCE", "AGENT"]]
            for host in data.hosts {
                rows.append([FleetText.printable(host.name), host.ssh.map(FleetText.printable) ?? "-", host.kind?.rawValue ?? "-", host.source?.rawValue ?? "-", host.agent.map(agentText) ?? "-"])
            }
            return Outcome(data: AnyEncodable(data), warnings: warnings, text: columns(rows, rightAligned: []))
        }
    }

    // MARK: - doctor

    /// Everything an agent should know before relying on fleetbar, in one
    /// call. The first problem of severity `error` is the call's error:
    /// UNAVAILABLE when the answers' source is not there at all (the app
    /// on the Mac, the Mac on a server), PRECONDITION otherwise.
    static func doctor(maxAge: Double, backend: some FleetBackend) async -> Outcome {
        let data = await backend.doctor(maxAge: maxAge)
        var outcome = Outcome(data: AnyEncodable(data), text: doctorText(data))
        let errors = data.problems.filter { $0.severity == "error" }
        if let first = errors.first {
            let down = errors.contains { unavailableProblems.contains($0.code) }
            let passing = errors.allSatisfy { $0.code.hasPrefix("HOST_") }
            outcome.failure = FleetFailure(
                down ? .unavailable : .precondition,
                first.code,
                errors.count == 1 ? first.message : "\(first.message) (\(errors.count - 1) more problem\(errors.count == 2 ? "" : "s") in data.problems)",
                retryable: passing,
                retryAfterMs: passing ? retryAfterNoFit : nil,
                hint: first.hint
            )
        }
        return outcome
    }

    // MARK: - Shared by the backends

    /// NOT_FOUND for `names` that are none of `known` (by name or ssh
    /// destination); nil when every one is.
    public static func notFound(_ names: [String], known: [FleetKnownHost]) -> FleetFailure? {
        let unknown = names.filter { name in !known.contains { $0.name == name || ($0.ssh != nil && $0.ssh == name) } }
        guard !unknown.isEmpty else { return nil }
        return FleetFailure(
            .notFound, "HOST_NOT_FOUND",
            "No host is named \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")).",
            hint: "`\(tool) hosts` lists the names: \(known.map(\.name).joined(separator: ", "))."
        )
    }

    /// The snapshot with `stale` judged against `maxAge`.
    public static func restaled(_ snapshot: FleetSnapshot, maxAge: Double) -> FleetSnapshot {
        var snapshot = snapshot
        snapshot.maxAgeSeconds = maxAge
        for index in snapshot.hosts.indices {
            let host = snapshot.hosts[index]
            snapshot.hosts[index].stale = host.sampledAt == nil || (host.ageSeconds ?? .infinity) > maxAge
        }
        return snapshot
    }

    /// Whether `directory` is one of PATH's.
    public static func isOnPath(_ directory: String, environment: [String: String]) -> Bool {
        (environment["PATH"] ?? "").split(separator: ":").contains { String($0) == directory || String($0) == directory + "/" }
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

    static func agentText(_ agent: FleetSnapshot.Agent) -> String {
        var parts = [agent.state] + [agent.version].compactMap(\.self)
        if let cli = agent.cli { parts.append("cli \(cli)") }
        if let skill = agent.skill { parts.append("skill \(skill)") }
        if let recorder = agent.recorder { parts.append("recorder " + recorderText(recorder)) }
        return parts.joined(separator: " ")
    }

    /// "running 1.2.0, newest 12m old, checked 3m ago": the newest bucket's
    /// age counts on until FleetBar next asks, so it comes with when it
    /// last did.
    static func recorderText(_ recorder: FleetSnapshot.Agent.Recorder) -> String {
        var text = recorder.state
        if let version = recorder.version { text += " " + version }
        if let seconds = recorder.newestAgeSeconds { text += ", newest \(age(seconds)) old" }
        if let seconds = recorder.checkedAgeSeconds { text += ", checked \(age(seconds)) ago" }
        return text
    }

    static func table(_ snapshot: FleetSnapshot) -> String {
        var rows = [["HOST", "KIND", "SOURCE", "AGE", "CPU", "LOAD 1m/5m", "CORES", "FREE", "MEM AVAIL/TOTAL", "DISK FREE", "STATE"]]
        for host in snapshot.hosts {
            let disk = host.disks?.max(by: { $0.freeBytes < $1.freeBytes })
            rows.append([
                FleetText.printable(host.name),
                host.kind?.rawValue ?? "-",
                host.source.rawValue,
                age(host.ageSeconds),
                host.cpu.map { "\(Int($0.percent.rounded()))%" } ?? "-",
                host.load.map { "\(FleetText.fixed($0.one, 2))/\(FleetText.fixed($0.five, 2))" } ?? "-",
                host.cores.map { String($0.logical) } ?? "-",
                host.headroom?.freeCores.map { FleetText.fixed($0, 1) } ?? "-",
                host.memory.map { "\(FleetText.bytes(Double($0.availableBytes)))/\(FleetText.bytes(Double($0.totalBytes)))" } ?? "-",
                disk.map { FleetText.bytes(Double($0.freeBytes)) } ?? "-",
                state(host),
            ])
        }
        return columns(rows, rightAligned: [4, 5, 6, 7, 8, 9])
    }

    static func processTables(_ snapshot: FleetSnapshot) -> String {
        var text = ""
        for host in snapshot.hosts {
            guard let processes = host.processes else {
                let why = switch host.source {
                case .fleet: "the owner's Mac sends no process lists to other hosts"
                default: host.reachable ? "the host was sampled a moment ago without one; ask again in a few seconds" : "unreachable"
                }
                text += "\n\(FleetText.printable(host.name)): no process list (\(why))\n"
                continue
            }
            let scope = host.processScope == .user ? "this user's processes" : "all users"
            text += "\n\(FleetText.printable(host.name)) (\(scope))\n"
            if processes.isEmpty {
                text += "  none listed\n"
                continue
            }
            var rows = [["PID", "USER", "CPU%", "RSS", "NAME"]]
            for process in processes.prefix(10) {
                rows.append([String(process.pid), FleetText.printable(process.user), FleetText.fixed(process.cpuPercent, 1), process.rssBytes.map { FleetText.shortBytes(Double($0)) } ?? "-", FleetText.printable(process.name)])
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
            text += "best: \(FleetText.printable(best.name))\(whereabouts(best))\n"
            text += "  \(headroom(best))\n"
        } else {
            text += "no host fits\(requirements(placement.requirements))\n"
        }
        let others = fitting.dropFirst().map { ($0, "") } + short.map { ($0, "does not fit: " + shortfall($0, placement.requirements)) }
        if !others.isEmpty {
            text += "others:\n"
            for (candidate, note) in others {
                text += "  \(FleetText.printable(candidate.name)): \(headroom(candidate))\(note.isEmpty ? "" : " — " + note)\n"
            }
        }
        if !skipped.isEmpty {
            text += "not considered:\n"
            for candidate in skipped {
                // A refresh cannot help a host that is not answering.
                let down = candidate.reasons.contains(.unreachable)
                text += "  \(FleetText.printable(candidate.name)): \(candidate.reasons.map { down && $0 == .stale ? "stale" : reason($0) }.joined(separator: ", "))\n"
            }
        }
        return text
    }

    /// " (ssh build-vm)", " (this Mac)" or " (this host)".
    static func whereabouts(_ candidate: PlacementResult.Candidate) -> String {
        if candidate.source == .here { return " (this host)" }
        if let ssh = candidate.ssh { return " (ssh \(FleetText.printable(ssh)))" }
        return candidate.kind == .local ? " (this Mac)" : ""
    }

    static func headroom(_ candidate: PlacementResult.Candidate) -> String {
        var parts: [String] = []
        if let free = candidate.headroom?.freeCores, let logical = candidate.logicalCores {
            parts.append("\(FleetText.fixed(free, 1)) free cores of \(logical)" + (candidate.loadFive.map { " (5-min load \(FleetText.fixed($0, 2)))" } ?? ""))
        }
        if let memory = candidate.headroom?.availableMemoryBytes {
            parts.append("\(FleetText.bytes(Double(memory))) memory available")
        }
        if let disk = candidate.maxDiskFreeBytes {
            parts.append("\(FleetText.bytes(Double(disk))) free on \(FleetText.printable(candidate.maxDiskMount ?? "a disk"))")
        }
        if candidate.headroom?.busy == true { parts.append("busy") }
        return parts.joined(separator: ", ")
    }

    static func requirements(_ requirements: PlacementRequirements) -> String {
        var parts: [String] = []
        if let cores = requirements.cores { parts.append("\(FleetText.compact(cores)) free cores") }
        if let memory = requirements.memoryBytes { parts.append("\(FleetText.bytes(Double(memory))) memory") }
        if let disk = requirements.diskBytes { parts.append("\(FleetText.bytes(Double(disk))) disk") }
        return parts.isEmpty ? "" : " with " + parts.joined(separator: ", ")
    }

    static func shortfall(_ candidate: PlacementResult.Candidate, _ requirements: PlacementRequirements) -> String {
        candidate.reasons.map { reason -> String in
            switch reason {
            case .cores: "needs \(FleetText.compact(requirements.cores ?? 0)) free cores"
            case .memory: "needs \(FleetText.bytes(Double(requirements.memoryBytes ?? 0))) memory"
            case .disk: "needs \(FleetText.bytes(Double(requirements.diskBytes ?? 0))) free on a disk"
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
        if let server = data.server {
            text += "host: \(FleetText.printable(server.name)) (this server; its fleetbar answers from what the owner's Mac sends)\n"
            text += "mac: " + (server.connected ? "connected" : "not connected")
            if let seconds = server.snapshotAgeSeconds { text += ", snapshot \(age(seconds)) old" }
            if let interval = server.intervalSeconds { text += ", sent every \(FleetText.compact(interval)) s" }
            if let version = data.app.version { text += ", FleetBar \(version)" }
            text += " (\(data.app.socketPath))\n"
        } else {
            text += "app: " + (data.app.running ? "running, version \(data.app.version ?? "?")" : "not running") + " (\(data.app.socketPath))\n"
        }
        text += "cli: \(data.cli.version), \(data.cli.installedPath) \(data.cli.linked ? "installed" : "missing"), \(data.cli.onPath ? "on PATH" : "not on PATH")\n"
        if let server = data.server {
            for skill in server.skills {
                text += "skill: \(skill.path) " + (skill.version.map { "version \($0)" } ?? "missing") + "\n"
            }
            text += "agent: \(data.agentVersion)\n"
            if let recorder = server.recorder {
                text += "recorder: \(recorderText(recorder))\n"
            }
        } else {
            text += "agents: this build installs \(data.agentVersion)\n"
        }
        if !data.hosts.isEmpty {
            var rows = [["HOST", "KIND", "REACHABLE", "AGE", "SOURCE", "AGENT"]]
            for host in data.hosts {
                rows.append([
                    FleetText.printable(host.name), host.kind?.rawValue ?? "-",
                    host.reachable.map { $0 ? "yes" : "no" } ?? "-",
                    age(host.ageSeconds) + (host.stale == true ? " (stale)" : ""),
                    host.source?.rawValue ?? "-",
                    host.agent.map(agentText) ?? "-",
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

    public init(appRunning: Bool, hosts: [Host]) {
        self.appRunning = appRunning
        self.hosts = hosts
    }

    public struct Host: Codable, Sendable, Equatable {
        /// What `--host` and `--only` take (an ssh destination also does).
        public var name: String
        public var ssh: String?
        public var kind: FleetSnapshot.Kind?
        public var source: FleetSnapshot.Source?
        /// Absent while the app is not running.
        public var reachable: Bool?
        public var agent: FleetSnapshot.Agent?

        public init(name: String, ssh: String? = nil, kind: FleetSnapshot.Kind? = nil, source: FleetSnapshot.Source? = nil, reachable: Bool? = nil, agent: FleetSnapshot.Agent? = nil) {
            self.name = name
            self.ssh = ssh
            self.kind = kind
            self.source = source
            self.reachable = reachable
            self.agent = agent
        }
    }
}

/// `fleetbar doctor`'s data.
public struct DoctorData: Codable, Sendable, Equatable {
    /// No problem of severity `error`.
    public var healthy: Bool
    /// The FleetBar app: on the Mac the one the CLI asks; on a server the
    /// owner's, as far as its connection says.
    public var app: App
    public var cli: CLI
    /// The agent version this build of FleetBar installs on servers (on a
    /// server: the agent answering).
    public var agentVersion: String
    public var hosts: [Host]
    public var problems: [Problem]
    /// On a server only: its link to the owner's Mac and its skills.
    public var server: Server?

    public init(healthy: Bool, app: App, cli: CLI, agentVersion: String, hosts: [Host], problems: [Problem], server: Server? = nil) {
        self.healthy = healthy
        self.app = app
        self.cli = cli
        self.agentVersion = agentVersion
        self.hosts = hosts
        self.problems = problems
        self.server = server
    }

    public struct App: Codable, Sendable, Equatable {
        public var running: Bool
        public var socketPath: String
        public var version: String?

        public init(running: Bool, socketPath: String, version: String? = nil) {
            self.running = running
            self.socketPath = socketPath
            self.version = version
        }
    }

    public struct CLI: Codable, Sendable, Equatable {
        public var version: String
        /// Where fleetbar is installed (`~/.local/bin/fleetbar`).
        public var installedPath: String
        /// It exists and runs.
        public var linked: Bool
        /// Its directory is on PATH.
        public var onPath: Bool

        public init(version: String, installedPath: String, linked: Bool, onPath: Bool) {
            self.version = version
            self.installedPath = installedPath
            self.linked = linked
            self.onPath = onPath
        }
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

        public init(name: String, kind: FleetSnapshot.Kind? = nil, reachable: Bool? = nil, stale: Bool? = nil, ageSeconds: Double? = nil, source: FleetSnapshot.Source? = nil, agent: FleetSnapshot.Agent? = nil) {
            self.name = name
            self.kind = kind
            self.reachable = reachable
            self.stale = stale
            self.ageSeconds = ageSeconds
            self.source = source
            self.agent = agent
        }
    }

    public struct Problem: Codable, Sendable, Equatable {
        public var code: String
        /// `error` (the doctor fails) or `warning`.
        public var severity: String
        public var message: String
        public var hint: String?

        public init(code: String, severity: String, message: String, hint: String? = nil) {
            self.code = code
            self.severity = severity
            self.message = message
            self.hint = hint
        }
    }

    public struct Server: Codable, Sendable, Equatable {
        /// This host's name in FleetBar (as the Mac calls it), or its
        /// hostname while the Mac is not connected.
        public var name: String
        /// FleetBar on the owner's Mac has this host's agent running.
        public var connected: Bool
        /// How old the Mac's latest snapshot is; nil without one.
        public var snapshotAgeSeconds: Double?
        /// How often the Mac sends one now: its round interval here.
        public var intervalSeconds: Double?
        /// The skill folders the agents here read.
        public var skills: [Skill]
        /// The recorder FleetBar runs here while the Mac is away.
        public var recorder: FleetSnapshot.Agent.Recorder?

        public init(name: String, connected: Bool, snapshotAgeSeconds: Double? = nil, intervalSeconds: Double? = nil, skills: [Skill] = [], recorder: FleetSnapshot.Agent.Recorder? = nil) {
            self.name = name
            self.connected = connected
            self.snapshotAgeSeconds = snapshotAgeSeconds
            self.intervalSeconds = intervalSeconds
            self.skills = skills
            self.recorder = recorder
        }

        public struct Skill: Codable, Sendable, Equatable {
            public var path: String
            /// From its SKILL.md; nil when it is not there.
            public var version: String?

            public init(path: String, version: String? = nil) {
                self.path = path
                self.version = version
            }
        }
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
