import Darwin
import FleetBarAgentKit
import Foundation

extension SnapshotSocket {
    /// `~/Library/Application Support/FleetBar/fleetbar.sock`, next to
    /// hosts.json; the user's temporary directory when that path is too
    /// long for a socket (103 bytes).
    public static var defaultPath: String {
        let directory = HostStore.defaultURL.deletingLastPathComponent().path(percentEncoded: false)
        let path = (directory.hasSuffix("/") ? directory : directory + "/") + "fleetbar.sock"
        if path.utf8.count <= maximumPathLength { return path }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let temporary = length > 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : NSTemporaryDirectory()
        return (temporary.hasSuffix("/") ? temporary : temporary + "/") + "fleetbar.sock"
    }
}

extension FleetCLI {
    /// fleetbar on the Mac: the app's socket, hosts.json, the one-off
    /// sampling and the terminal, so the tests can give their own.
    public struct Context: FleetBackend {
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

        // MARK: Names

        public func check(names: [String]) async -> FleetFailure? {
            guard !names.isEmpty else { return nil }
            let entries: [HostEntry]
            do {
                entries = try hosts()
            } catch {
                return FleetCLI.hostsFileFailure(error)
            }
            return FleetCLI.notFound(names, known: entries.map { FleetKnownHost(name: $0.name, ssh: $0.ssh) })
        }

        // MARK: The snapshot

        /// The app's snapshot (after a refresh when asked, or when
        /// processes are, which the app keeps only while the popover is
        /// open), else one sampling of the CLI's own with a warning. A
        /// refresh that does not come back in time is a TIMEOUT.
        public func snapshot(names: [String], processes: Bool, refresh: Bool, maxAge: Double) async -> Swift.Result<(FleetSnapshot, [FleetWarning]), FleetFailure> {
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
            let timeout = snapshotTimeout + (refreshing ? SnapshotRequest.defaultTimeout : 0)
            switch SnapshotClient.send(request, to: socketPath, timeout: timeout) {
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
                    return .success((FleetCLI.restaled(snapshot, maxAge: maxAge), warnings))
                }
                if let failure = try? FleetSnapshot.decoder.decode(SnapshotFailure.self, from: data) {
                    return .failure(FleetFailure(.generalError, "APP_REFUSED", "FleetBar refused the request: \(failure.error).", hint: "Run `\(FleetCLI.tool) doctor`; quit and reopen FleetBar if it persists."))
                }
                return .failure(FleetFailure(.generalError, "APP_ANSWER_UNREADABLE", "FleetBar's answer could not be read.", hint: "Quit FleetBar and open the app this CLI came with."))
            case .failure(.timedOut):
                return .failure(FleetFailure(
                    .timeout, "APP_TIMEOUT", "FleetBar did not answer within \(Int(timeout)) s.",
                    retryable: true, retryAfterMs: 5_000,
                    hint: "Run `\(FleetCLI.tool) doctor`; try again without --refresh for the readings the app already has."
                ))
            case .failure(.notRunning):
                break
            case let .failure(.failed(reason)):
                return .failure(FleetFailure(.unavailable, "APP_UNREACHABLE", "FleetBar's socket could not be reached (\(reason)).", retryable: true, retryAfterMs: 5_000, hint: "Run `\(FleetCLI.tool) doctor`."))
            }
            let entries: [HostEntry]
            do {
                entries = try hosts()
            } catch {
                return .failure(FleetCLI.hostsFileFailure(error))
            }
            let chosen = names.isEmpty ? entries : entries.filter { host in names.contains { $0 == host.name || $0 == host.ssh } }
            let warning = FleetWarning(code: "APP_NOT_RUNNING", message: "FleetBar is not running; every host was sampled once by fleetbar itself (source oneshot).")
            return .success((await oneshot(chosen, processes, maxAge), [warning]))
        }

        // MARK: hosts

        /// Discovery: the hosts of hosts.json, the names `--host` and
        /// `--only` take, with what the app knows of each.
        public func hosts() async -> Swift.Result<(HostsData, [FleetWarning]), FleetFailure> {
            let entries: [HostEntry]
            do {
                entries = try hosts()
            } catch {
                return .failure(FleetCLI.hostsFileFailure(error))
            }
            var warnings: [FleetWarning] = []
            var known: [String: FleetSnapshot.Host] = [:]
            var running = false
            switch SnapshotClient.send(SnapshotRequest(request: .snapshot), to: socketPath, timeout: snapshotTimeout) {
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
            return .success((HostsData(appRunning: running, hosts: hosts), warnings))
        }

        // MARK: doctor

        /// The app and its socket, the versions, each host's answer,
        /// freshness, agent and the fleetbar installed for its agents, and
        /// the setup that is missing.
        public func doctor(maxAge: Double) async -> DoctorData {
            var problems: [DoctorData.Problem] = []
            var app = DoctorData.App(running: false, socketPath: socketPath, version: nil)
            var hosts: [DoctorData.Host] = []
            let entries: [HostEntry]
            do {
                entries = try self.hosts()
            } catch {
                entries = []
                let failure = FleetCLI.hostsFileFailure(error)
                problems.append(.init(code: failure.code, severity: "error", message: failure.message, hint: failure.hint))
            }
            switch SnapshotClient.send(SnapshotRequest(request: .snapshot, maxAge: maxAge), to: socketPath, timeout: snapshotTimeout) {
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
                            problems.append(.init(code: "HOST_STALE", severity: "error", message: "\(host.name)'s reading is older than \(Int(maxAge)) s.", hint: "Run `\(FleetCLI.tool) status --host \"\(host.name)\" --refresh`."))
                        }
                        switch host.agent?.state {
                        case "failed":
                            problems.append(.init(code: "AGENT_FAILED", severity: "warning", message: "\(host.name)'s agent failed; FleetBar reads it with MachineStatus's commands meanwhile.", hint: "FleetBar's settings say why; it tries the agent again later."))
                        case "unsupported":
                            problems.append(.init(code: "AGENT_UNSUPPORTED", severity: "warning", message: "No FleetBar agent is built for \(host.name)'s platform; it is read with MachineStatus's commands.", hint: nil))
                        default:
                            break
                        }
                        if let problem = host.agent?.problem {
                            problems.append(.init(code: "SERVER_CLI_FAILED", severity: "warning", message: "fleetbar for \(host.name)'s agents could not be installed there: \(problem).", hint: "FleetBar tries again when it next connects to the host."))
                        }
                        switch host.agent?.recorder?.state {
                        case "stopped":
                            problems.append(.init(code: "RECORDER_NOT_RUNNING", severity: "warning", message: "\(host.name)'s recorder is installed but not running, so the charts keep gaps while the Mac is away.", hint: "FleetBar starts it when it next connects to the host."))
                        case "failed":
                            problems.append(.init(code: "RECORDER_FAILED", severity: "warning", message: "\(host.name)'s recorder could not be installed or started: \(host.agent?.recorder?.problem ?? "unknown").", hint: "FleetBar tries again when it next connects to the host."))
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
                hosts = entries.map { .init(name: $0.name, kind: $0.isLocal ? .local : nil) }
            case .failure(.timedOut):
                app.running = true
                problems.append(.init(code: "APP_TIMEOUT", severity: "error", message: "FleetBar did not answer within \(Int(snapshotTimeout)) s.", hint: "Quit and reopen FleetBar if this repeats."))
            case let .failure(.failed(reason)):
                problems.append(.init(code: "APP_UNREACHABLE", severity: "error", message: "FleetBar's socket could not be reached (\(reason)).", hint: "Quit and reopen FleetBar."))
            }
            let cli = FleetCLI.installedCLI(path: installedPath, environment: environment)
            if !cli.linked {
                problems.append(.init(code: "CLI_NOT_INSTALLED", severity: "error", message: "\(cli.installedPath) is missing or broken.", hint: "Run scripts/install-cli.sh in FleetBar's repository."))
            } else if !cli.onPath {
                problems.append(.init(code: "CLI_NOT_ON_PATH", severity: "error", message: "\((cli.installedPath as NSString).deletingLastPathComponent) is not on PATH.", hint: "Add it to PATH in the shell's profile, or call fleetbar by its full path."))
            }
            let errors = problems.filter { $0.severity == "error" }
            return DoctorData(healthy: errors.isEmpty, app: app, cli: cli, agentVersion: AgentProtocol.version, hosts: hosts, problems: problems)
        }
    }

    public static func run(_ arguments: [String], context: Context) async -> CLIOutput {
        await run(arguments, backend: context)
    }

    static func installedCLI(path: String, environment: [String: String]) -> DoctorData.CLI {
        let linked = FileManager.default.isExecutableFile(atPath: path)
        let directory = (path as NSString).deletingLastPathComponent
        return DoctorData.CLI(version: FleetBarVersion.current, installedPath: path, linked: linked, onPath: isOnPath(directory, environment: environment))
    }

    static func hostsFileFailure(_ error: any Error) -> FleetFailure {
        FleetFailure(.generalError, "HOSTS_FILE_UNREADABLE", "hosts.json could not be read: \(error).", hint: "Fix ~/Library/Application Support/FleetBar/hosts.json, or remove it to start again with this Mac only.")
    }
}
