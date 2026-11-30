@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import os
import Testing

/// The agents' CLI against a made-up app (a socket of the test's own) or
/// none: its command lines, its envelope, exit codes and self-description.
@Suite(.serialized) struct FleetCLITests {
    private static let hosts = [SnapshotFixtures.mac, SnapshotFixtures.linux, SnapshotFixtures.studio, SnapshotFixtures.down]

    /// A context whose stdout is not a terminal, as an agent runs it.
    private static func context(socket path: String = "/tmp/fbcli-none-\(getpid())/fleetbar.sock", terminal: Bool = false, environment: [String: String] = ["PATH": "/usr/bin:/home/me/.local/bin"], oneshots: OSAllocatedUnfairLock<Int> = .init(initialState: 0), allDown: Bool = false) -> FleetCLI.Context {
        var context = FleetCLI.Context(socketPath: path, hosts: { Self.hosts }, oneshot: { chosen, processes, maxAge in
            oneshots.withLock { $0 += 1 }
            var snapshot = SnapshotFixtures.snapshot(processes: processes, maxAge: maxAge)
            snapshot.appRunning = false
            snapshot.hosts = snapshot.hosts.filter { host in chosen.contains { $0.name == host.name } }
            for index in snapshot.hosts.indices {
                snapshot.hosts[index].source = .oneshot
                if allDown { snapshot.hosts[index].reachable = false }
            }
            return snapshot
        })
        context.stdoutIsTerminal = terminal
        context.environment = environment
        context.installedPath = "/home/me/.local/bin/fleetbar"
        return context
    }

    /// A made-up app answering every request with the fixtures' snapshot.
    private static func app(at directory: String, requests: OSAllocatedUnfairLock<[SnapshotRequest]> = .init(initialState: []), answer: (@Sendable (SnapshotRequest) async -> Data)? = nil) throws -> SnapshotServer {
        let server = SnapshotServer(path: directory + "/fleetbar.sock") { request in
            requests.withLock { $0.append(request) }
            if let answer { return await answer(request) }
            var snapshot = SnapshotFixtures.snapshot(processes: request.processes ?? false, maxAge: request.maxAge ?? 120)
            snapshot.appVersion = FleetBarVersion.current
            snapshot.hosts[1].agent = FleetSnapshot.Agent(state: "inUse", version: "1.0.0")
            return try! FleetSnapshot.encoder(pretty: false).encode(snapshot)
        }
        try server.start()
        return server
    }

    private struct Envelope: Decodable {
        var ok: Bool
        var error: ErrorBody?
        var warnings: [FleetWarning]
        var meta: Meta

        struct ErrorBody: Decodable {
            var code: String
            var message: String
            var retryable: Bool
            var retryAfterMs: Int?
            var hint: String?
            var phase: String?
        }

        struct Meta: Decodable {
            var tool: String
            var version: String
            var schemaVersion: Int
            var command: String?
            var exitCode: Int32
            var durationMs: Int
            var help: Bool?
            var schemaRef: String?
        }
    }

    /// One JSON document on stdout, its five keys present.
    private func envelope(_ output: CLIOutput) throws -> Envelope {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["ok", "data", "error", "warnings", "meta"])
        let envelope = try FleetSnapshot.decoder.decode(Envelope.self, from: Data(output.stdout.utf8))
        #expect(envelope.meta.exitCode == output.status)
        #expect(envelope.ok == (output.status == 0))
        #expect(envelope.meta.tool == "fleetbar" && envelope.meta.version == FleetBarVersion.current && envelope.meta.schemaVersion == 1)
        return envelope
    }

    private func data<Value: Decodable>(_ type: Value.Type, _ output: CLIOutput) throws -> Value {
        try FleetSnapshot.decoder.decode(DataOnly<Value>.self, from: Data(output.stdout.utf8)).data
    }

    // MARK: Format and streams

    @Test func jsonWhenStdoutIsNotATerminalTableWhenItIs() async throws {
        let directory = "/tmp/fbcli-\(getpid())-format"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory)
        defer { server.stop() }
        let path = directory + "/fleetbar.sock"

        var output = await FleetCLI.run(["status"], context: Self.context(socket: path))
        #expect(try envelope(output).ok)
        output = await FleetCLI.run(["status"], context: Self.context(socket: path, terminal: true))
        #expect(output.stdout.hasPrefix("HOST"))
        #expect(output.stderr.isEmpty)
        // The flags win, either way and in either place.
        output = await FleetCLI.run(["status", "--format", "table"], context: Self.context(socket: path))
        #expect(output.stdout.hasPrefix("HOST"))
        output = await FleetCLI.run(["--json", "status"], context: Self.context(socket: path, terminal: true))
        #expect(try envelope(output).ok)
        // CI or NO_COLOR selects JSON even on a terminal.
        output = await FleetCLI.run(["status"], context: Self.context(socket: path, terminal: true, environment: ["CI": "true"]))
        #expect(try envelope(output).ok)
        output = await FleetCLI.run(["status"], context: Self.context(socket: path, terminal: true, environment: ["NO_COLOR": ""]))
        #expect(try envelope(output).ok)
        // No colour codes anywhere.
        #expect(!output.stdout.contains("\u{1B}["))
    }

    // MARK: Success and each error

    @Test func statusAndPickSucceedFromTheApp() async throws {
        let directory = "/tmp/fbcli-\(getpid())-ok"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let requests = OSAllocatedUnfairLock<[SnapshotRequest]>(initialState: [])
        let server = try Self.app(at: directory, requests: requests)
        defer { server.stop() }
        let context = Self.context(socket: directory + "/fleetbar.sock")

        var output = await FleetCLI.run(["status"], context: context)
        var envelope = try envelope(output)
        #expect(envelope.ok && envelope.error == nil && envelope.warnings.isEmpty && envelope.meta.command == "status")
        let snapshot = try data(FleetSnapshot.self, output)
        #expect(snapshot.appRunning && snapshot.hosts.count == 4)
        #expect(snapshot.hosts[1].agent == FleetSnapshot.Agent(state: "inUse", version: "1.0.0"))
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .snapshot, maxAge: 120))

        output = await FleetCLI.run(["pick", "--cores", "4", "--memory", "8G"], context: context)
        envelope = try self.envelope(output)
        #expect(output.status == 0)
        let placement = try data(PlacementResult.self, output)
        #expect(placement.best?.name == "Build VM")
        #expect(placement.best?.ssh == "build-vm")
        #expect(placement.candidates.first == placement.best)

        // --refresh and --procs ask the app for a round.
        _ = await FleetCLI.run(["status", "--host", "Build VM", "--refresh"], context: context)
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .refresh, hosts: ["Build VM"], maxAge: 0, timeout: SnapshotRequest.defaultTimeout))
        _ = await FleetCLI.run(["status", "--procs"], context: context)
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .refresh, processes: true, maxAge: 120, timeout: SnapshotRequest.defaultTimeout))
    }

    @Test func noHostFittingIsARetryablePrecondition() async throws {
        let directory = "/tmp/fbcli-\(getpid())-nofit"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory)
        defer { server.stop() }
        let output = await FleetCLI.run(["pick", "--cores", "64"], context: Self.context(socket: directory + "/fleetbar.sock"))
        #expect(output.status == 4)
        let envelope = try envelope(output)
        #expect(envelope.error?.code == "NO_HOST_FITS")
        #expect(envelope.error?.retryable == true)
        #expect(envelope.error?.retryAfterMs == 30_000)
        #expect(envelope.error?.hint != nil)
        // The data still says why each host does not fit, and best is
        // null, not absent.
        let placement = try data(PlacementResult.self, output)
        #expect(placement.best == nil)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        #expect((object["data"] as? [String: Any])?["best"] is NSNull)
        // Nothing to refresh: the only stale host is the one not answering.
        #expect(envelope.error?.hint?.contains("--refresh") == false)
        #expect(placement.candidates.first { $0.name == "Build VM" }?.reasons == [.cores])
        // A one-line message for a person on stderr.
        #expect(output.stderr.hasPrefix("fleetbar: No host fits") && output.stderr.split(separator: "\n").count == 1)
    }

    @Test func anUnknownHostIsNotFound() async throws {
        var output = await FleetCLI.run(["status", "--host", "Nowhere"], context: Self.context())
        #expect(output.status == 5)
        #expect(try envelope(output).error?.code == "HOST_NOT_FOUND")
        output = await FleetCLI.run(["pick", "--only", "Build VM,Gone"], context: Self.context())
        #expect(output.status == 5)
        // An ssh destination names a host too.
        output = await FleetCLI.run(["status", "--host", "build-vm"], context: Self.context())
        #expect(output.status == 0)
    }

    @Test func withoutTheAppItSamplesOnceAndWarns() async throws {
        let oneshots = OSAllocatedUnfairLock(initialState: 0)
        let output = await FleetCLI.run(["status"], context: Self.context(oneshots: oneshots))
        #expect(output.status == 0)
        #expect(oneshots.withLock { $0 } == 1)
        let envelope = try envelope(output)
        #expect(envelope.warnings.map(\.code) == ["APP_NOT_RUNNING"])
        #expect(output.stderr.hasPrefix("fleetbar: warning:"))
        let snapshot = try data(FleetSnapshot.self, output)
        #expect(!snapshot.appRunning && snapshot.hosts.allSatisfy { $0.source == .oneshot })
    }

    @Test func withoutTheAppAndNoHostAnsweringItIsUnavailable() async throws {
        var output = await FleetCLI.run(["status"], context: Self.context(allDown: true))
        #expect(output.status == 12)
        #expect(try envelope(output).error?.code == "ALL_HOSTS_UNREACHABLE")
        #expect(try envelope(output).error?.retryable == true)
        output = await FleetCLI.run(["pick"], context: Self.context(allDown: true))
        #expect(output.status == 12)
    }

    @Test func anAppThatDoesNotAnswerInTimeIsATimeout() async throws {
        let directory = "/tmp/fbcli-\(getpid())-slow"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory) { _ in
            try? await Task.sleep(for: .seconds(1.5))
            return Data()
        }
        defer { server.stop() }
        var context = Self.context(socket: directory + "/fleetbar.sock")
        context.snapshotTimeout = 0.5
        let output = await FleetCLI.run(["status"], context: context)
        #expect(output.status == 10)
        let envelope = try envelope(output)
        #expect(envelope.error?.code == "APP_TIMEOUT")
        #expect(envelope.error?.retryable == true)
    }

    @Test func anAppThatRefusesIsAGeneralError() async throws {
        let directory = "/tmp/fbcli-\(getpid())-refuse"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory) { _ in SnapshotFailure(error: "FleetBar is quitting").line.dropLast() }
        defer { server.stop() }
        let output = await FleetCLI.run(["status"], context: Self.context(socket: directory + "/fleetbar.sock"))
        #expect(output.status == 1)
        #expect(try envelope(output).error?.code == "APP_REFUSED")
    }

    // MARK: Arguments

    @Test(arguments: [
        (["status", "--bogus"], "UNKNOWN_FLAG"), (["status", "extra"], "UNEXPECTED_ARGUMENT"),
        (["status", "--host"], "MISSING_VALUE"), (["status", "--host", "--refresh"], "MISSING_VALUE"), (["status", "--host="], "MISSING_VALUE"),
        (["status", "--max-age", "-1"], "INVALID_VALUE"), (["status", "--max-age", "86401"], "INVALID_VALUE"), (["status", "--max-age", "soon"], "INVALID_VALUE"),
        (["status", "--procs=yes"], "INVALID_VALUE"), (["status", "--refresh", "--refresh"], "DUPLICATE_FLAG"),
        (["pick", "--cores"], "MISSING_VALUE"), (["pick", "--cores", "0"], "INVALID_VALUE"), (["pick", "--cores", "1e3"], "INVALID_VALUE"),
        (["pick", "--memory", "8X"], "INVALID_VALUE"), (["pick", "--memory", "0"], "INVALID_VALUE"), (["pick", "--disk", "G"], "INVALID_VALUE"),
        (["pick", "--memory", "8G", "--memory", "4G"], "DUPLICATE_FLAG"), (["pick", "--only", "A,,B"], "INVALID_VALUE"),
        (["pick", "--host", "A"], "UNKNOWN_FLAG"), (["hosts", "--refresh"], "UNKNOWN_FLAG"), (["doctor", "now"], "UNEXPECTED_ARGUMENT"),
        (["stats"], "UNKNOWN_COMMAND"), (["--bogus"], "UNKNOWN_FLAG"), (["--format", "yaml", "status"], "INVALID_VALUE"),
        (["--json", "--format", "table", "status"], "CONFLICTING_FLAGS"),
    ] as [([String], String)])
    func mistakesAreArgumentErrorsBeforeAnythingRuns(arguments: [String], code: String) async throws {
        let oneshots = OSAllocatedUnfairLock(initialState: 0)
        let output = await FleetCLI.run(arguments, context: Self.context(oneshots: oneshots))
        #expect(output.status == 2)
        let envelope = try envelope(output)
        #expect(envelope.error?.code == code)
        #expect(envelope.error?.phase == "validation")
        #expect(envelope.error?.retryable == false)
        #expect(envelope.error?.hint != nil)
        #expect(oneshots.withLock { $0 } == 0)
    }

    @Test func goodCommandLinesParse() throws {
        #expect(try FleetCLI.parse(["status"]).get() == FleetCall(.status(StatusOptions())))
        #expect(try FleetCLI.parse(["status", "--host", "A", "--host=B", "--procs", "--max-age", "30"]).get() == FleetCall(.status(StatusOptions(hosts: ["A", "B"], processes: true, maxAge: 30))))
        #expect(try FleetCLI.parse(["--json", "pick", "--cores", "0.5", "--memory=8G", "--only", "A,B", "--exclude", "C", "--exclude=D"]).get()
            == FleetCall(.pick(PickOptions(requirements: PlacementRequirements(cores: 0.5, memoryBytes: 8 << 30, only: ["A", "B"], exclude: ["C", "D"]))), format: .json))
        #expect(try FleetCLI.parse(["pick", "--format=table"]).get() == FleetCall(.pick(PickOptions()), format: .table))
        #expect(try FleetCLI.parse(["hosts"]).get() == FleetCall(.hosts))
        #expect(try FleetCLI.parse(["doctor", "--max-age", "60"]).get() == FleetCall(.doctor(maxAge: 60)))
        #expect(try FleetCLI.parse([]).get() == FleetCall(.help(nil)))
        #expect(try FleetCLI.parse(["help", "pick"]).get() == FleetCall(.help(.pick)))
        #expect(try FleetCLI.parse(["pick", "--help"]).get() == FleetCall(.help(.pick)))
        #expect(try FleetCLI.parse(["--version"]).get() == FleetCall(.version))
        #expect(try FleetCLI.parse(["-V", "--json"]).get() == FleetCall(.version, format: .json))
        #expect(try FleetCLI.parse(["--schema"]).get() == FleetCall(.schema(nil)))
        #expect(try FleetCLI.parse(["status", "--schema"]).get() == FleetCall(.schema(.status)))
        #expect(try FleetCLI.parse(["--print-schema"]).get() == FleetCall(.schema(nil)))
    }

    // MARK: Self-description

    @Test func helpIsTextOnATerminalAndAStubPlusStderrOtherwise() async throws {
        var output = await FleetCLI.run(["--help"], context: Self.context(terminal: true))
        #expect(output.status == 0)
        #expect(output.stdout.contains("Commands:") && output.stdout.contains("Exit codes:") && output.stdout.contains("Examples:"))
        output = await FleetCLI.run([], context: Self.context())
        #expect(output.status == 0)
        let envelope = try envelope(output)
        #expect(envelope.meta.help == true && envelope.meta.schemaRef == "fleetbar --schema")
        #expect(output.stderr.contains("Commands:"))
        output = await FleetCLI.run(["pick", "--help"], context: Self.context())
        #expect(try self.envelope(output).meta.schemaRef == "fleetbar pick --schema")
        #expect(output.stderr.contains("--memory SIZE") && output.stderr.contains("4  PRECONDITION"))
        // Every command's help lists its flags and ends with examples.
        for command in FleetCommand.allCases {
            let text = FleetHelp.text(for: command)
            #expect(text.contains("Exit codes:") && text.contains("Examples:"), "\(command)")
            #expect(text.split(separator: "\n").count < 40, "\(command)'s help is short")
        }
        #expect(FleetHelp.root.split(separator: "\n").count < 40)
    }

    @Test func versionIsOneLineOrAnEnvelope() async throws {
        var output = await FleetCLI.run(["--version"], context: Self.context(terminal: true))
        #expect(output.stdout == "fleetbar \(FleetBarVersion.current)\n")
        output = await FleetCLI.run(["--version"], context: Self.context())
        #expect(try envelope(output).ok)
    }

    @Test func theSchemaListsEveryCommandFlagAndExitCode() async throws {
        let output = await FleetCLI.run(["--schema"], context: Self.context())
        #expect(output.status == 0)
        #expect(try envelope(output).ok)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        let manifest = try #require(root["data"] as? [String: Any])
        #expect(manifest["tool"] as? String == "fleetbar")
        let codes = try #require(manifest["exitCodes"] as? [String: [String: Any]])
        #expect(Set(codes.keys) == Set(FleetExit.allCases.map { String($0.rawValue) }))
        #expect(manifest["envelope"] is [String: Any])
        let commands = try #require(manifest["commands"] as? [String: [String: Any]])
        #expect(Set(commands.keys) == Set(FleetCommand.allCases.map(\.rawValue)))
        for (name, command) in commands {
            // The top-level exit codes list every code a command gives.
            for (code, entry) in command["exitCodes"] as? [String: [String: Any]] ?? [:] {
                let all = Set(codes[code]?["errorCodes"] as? [String] ?? [])
                #expect(Set(entry["errorCodes"] as? [String] ?? []).isSubset(of: all), "\(name) \(code)")
            }
            #expect(command["readOnly"] as? Bool == true && command["sideEffects"] as? Bool == false, "\(name)")
            let exits = try #require(command["exitCodes"] as? [String: [String: Any]])
            #expect(exits["0"]?["name"] as? String == "SUCCESS", "\(name)")
            #expect(exits["2"]?["name"] as? String == "ARG_ERROR", "\(name)")
            for (code, entry) in exits {
                // The spec's invariant: retryable only without side effects.
                #expect(entry["sideEffects"] as? String == "none", "\(name) \(code)")
                #expect(FleetExit(rawValue: Int32(code)!)?.name == entry["name"] as? String, "\(name) \(code)")
                for errorCode in entry["errorCodes"] as? [String] ?? [] {
                    #expect(errorCode.range(of: "^[A-Z][A-Z0-9_]+$", options: .regularExpression) != nil, "\(errorCode)")
                }
            }
            let schema = try #require(command["outputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object", "\(name)")
            #expect(command["parameters"] is [[String: Any]], "\(name)")
        }
        // One command's entry.
        let one = await FleetCLI.run(["pick", "--schema"], context: Self.context())
        let entry = try #require((try JSONSerialization.jsonObject(with: Data(one.stdout.utf8)) as? [String: Any])?["data"] as? [String: Any])
        #expect(entry["name"] as? String == "pick")
        #expect((entry["exitCodes"] as? [String: Any])?["4"] != nil)
    }

    @Test func everyErrorCodeACommandGivesIsDeclaredUnderItsExit() {
        // The codes the code paths above produced, by command and exit.
        let produced: [(FleetCommand, FleetExit, String)] = [
            (.pick, .precondition, "NO_HOST_FITS"), (.status, .notFound, "HOST_NOT_FOUND"), (.pick, .notFound, "HOST_NOT_FOUND"),
            (.status, .unavailable, "ALL_HOSTS_UNREACHABLE"), (.pick, .unavailable, "ALL_HOSTS_UNREACHABLE"),
            (.status, .timeout, "APP_TIMEOUT"), (.status, .generalError, "APP_REFUSED"), (.hosts, .generalError, "HOSTS_FILE_UNREADABLE"),
            (.doctor, .unavailable, "APP_NOT_RUNNING"), (.doctor, .precondition, "CLI_NOT_ON_PATH"), (.doctor, .precondition, "HOST_UNREACHABLE"),
        ]
        for (command, exit, code) in produced {
            let declared = FleetManifest.entry(for: command).exitCodes[String(exit.rawValue)]?.errorCodes ?? []
            #expect(declared.contains(code), "\(command) \(exit.name) \(code)")
        }
    }

    @Test func theCLIsVersionIsTheAppsVersion() throws {
        // Support/Info.plist is what the app reports; the CLI says the same.
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Support/Info.plist")
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        #expect(info["CFBundleShortVersionString"] as? String == FleetBarVersion.current)
    }

    // MARK: hosts and doctor

    @Test func hostsListsTheNamesWithWhatTheAppKnows() async throws {
        let directory = "/tmp/fbcli-\(getpid())-hosts"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory)
        defer { server.stop() }
        var output = await FleetCLI.run(["hosts"], context: Self.context(socket: directory + "/fleetbar.sock"))
        #expect(output.status == 0)
        var hosts = try data(HostsData.self, output)
        #expect(hosts.appRunning)
        #expect(hosts.hosts.map(\.name) == ["This Mac", "Build VM", "Studio Mac", "Old VM"])
        #expect(hosts.hosts[1].kind == .linux && hosts.hosts[1].source == .agent && hosts.hosts[1].agent?.state == "inUse")
        // Without the app: the names still, from hosts.json, and a warning.
        output = await FleetCLI.run(["hosts"], context: Self.context())
        #expect(output.status == 0)
        hosts = try data(HostsData.self, output)
        #expect(!hosts.appRunning && hosts.hosts.count == 4 && hosts.hosts[0].kind == .local && hosts.hosts[1].kind == nil)
        #expect(try envelope(output).warnings.map(\.code) == ["APP_NOT_RUNNING"])
    }

    @Test func doctorFindsWhatIsMissing() async throws {
        // No app: UNAVAILABLE, with a hint to open it.
        var output = await FleetCLI.run(["doctor"], context: Self.context())
        #expect(output.status == 12)
        var envelope = try envelope(output)
        #expect(envelope.error?.code == "APP_NOT_RUNNING" && envelope.error?.hint != nil)
        var doctor = try data(DoctorData.self, output)
        #expect(!doctor.healthy && !doctor.app.running && doctor.hosts.count == 4)

        // The app, but a host down and fleetbar not on PATH: PRECONDITION.
        let directory = "/tmp/fbcli-\(getpid())-doctor"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = try Self.app(at: directory)
        defer { server.stop() }
        let link = FileManager.default.temporaryDirectory.appending(path: "fbcli-bin-\(getpid())").path(percentEncoded: false)
        try? FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: link) }
        try? FileManager.default.createSymbolicLink(atPath: link + "/fleetbar", withDestinationPath: "/usr/bin/true")
        var context = Self.context(socket: directory + "/fleetbar.sock", environment: ["PATH": "/usr/bin"])
        context.installedPath = link + "/fleetbar"
        output = await FleetCLI.run(["doctor"], context: context)
        #expect(output.status == 4)
        envelope = try self.envelope(output)
        doctor = try data(DoctorData.self, output)
        #expect(doctor.app.running && doctor.app.version == FleetBarVersion.current)
        #expect(doctor.cli.linked && !doctor.cli.onPath)
        #expect(Set(doctor.problems.map(\.code)) == ["HOST_UNREACHABLE", "CLI_NOT_ON_PATH"])
        #expect(envelope.error?.code == "HOST_UNREACHABLE")

        // On PATH, and asked only about fresh hosts: healthy but for the
        // host that stopped answering.
        context.environment = ["PATH": "/usr/bin:" + link]
        output = await FleetCLI.run(["doctor"], context: context)
        doctor = try data(DoctorData.self, output)
        #expect(doctor.problems.map(\.code) == ["HOST_UNREACHABLE"])
        #expect(try self.envelope(output).error?.retryable == true)
    }
}

/// An envelope's `data` alone.
private struct DataOnly<Value: Decodable>: Decodable {
    var data: Value
}
