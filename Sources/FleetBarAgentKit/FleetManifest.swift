#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// fleetbar's self-description: `--help` for a person or an agent reading
// prose, `--schema` for one that parses. Both come from the declarations
// here, so they list the same commands, flags and exit codes.

/// One flag of a command, as `--schema` declares it.
struct FleetParameter: Encodable {
    var name: String
    /// string, number, boolean or size (8G, 512M: powers of 1024).
    var type: String
    var description: String
    var repeatable = false
    var defaultValue: String?
    var values: [String]?

    enum CodingKeys: String, CodingKey {
        case name, type, description, repeatable
        case defaultValue = "default"
        case values = "enum"
    }
}

/// One exit code a command may end with (CLI Agent Spec REQ-C-001).
struct FleetExitEntry: Encodable {
    var name: String
    var description: String
    var retryable: Bool
    /// What happened by the time it exits: always "none" here.
    var sideEffects = "none"
    /// The `error.code` values the command gives with it.
    var errorCodes: [String]
}

/// One command in `--schema`.
struct FleetCommandEntry: Encodable {
    var name: String
    var description: String
    var usage: String
    var readOnly = true
    var sideEffects = false
    var dangerLevel = "safe"
    var parameters: [FleetParameter]
    var exitCodes: [String: FleetExitEntry]
    /// JSON Schema (draft-07) of the envelope's `data`.
    var outputSchema: JSONValue
    var examples: [String]
}

/// `fleetbar --schema`'s data.
struct FleetManifestData: Encodable {
    var tool = FleetCLI.tool
    var version = FleetBarVersion.current
    var schemaVersion = FleetSnapshot.schemaVersion
    var description: String
    var globalFlags: [FleetParameter]
    /// Every exit code fleetbar uses.
    var exitCodes: [String: FleetExitEntry]
    /// The envelope every JSON answer comes in.
    var envelope: JSONValue
    var commands: [String: FleetCommandEntry]
}

enum FleetManifest {
    static let description = "Where to run work: this Mac and the machines it reaches over SSH, as the FleetBar menu bar app reads them. Every command is read-only; there is no auth and no write path."

    static let globalFlags = [
        FleetParameter(name: "--format", type: "string", description: "Output format. Default: json when stdout is not a terminal (or CI or NO_COLOR is set), table otherwise.", values: ["json", "table"]),
        FleetParameter(name: "--json", type: "boolean", description: "Same as --format json."),
        FleetParameter(name: "--help", type: "boolean", description: "Help; in JSON mode on stderr, with a stub envelope on stdout."),
        FleetParameter(name: "--version", type: "boolean", description: "The tool's version."),
        FleetParameter(name: "--schema", type: "boolean", description: "This manifest; after a command, that command's entry."),
    ]

    static let argumentCodes = ["UNKNOWN_COMMAND", "UNKNOWN_FLAG", "UNEXPECTED_ARGUMENT", "MISSING_VALUE", "INVALID_VALUE", "DUPLICATE_FLAG", "CONFLICTING_FLAGS"]

    static func entry(_ exit: FleetExit, _ description: String, retryable: Bool = false, codes: [String] = []) -> (String, FleetExitEntry) {
        (String(exit.rawValue), FleetExitEntry(name: exit.name, description: description, retryable: retryable, errorCodes: codes))
    }

    static let maxAgeParameter = FleetParameter(name: "--max-age", type: "number", description: "Seconds after which a host's reading counts as stale.", defaultValue: "120")

    static func entry(for command: FleetCommand) -> FleetCommandEntry {
        let argument = entry(.argError, "The command line is wrong; nothing ran.", codes: argumentCodes)
        switch command {
        case .status:
            return FleetCommandEntry(
                name: "status",
                description: "Every host's latest reading from the running app: freshness and source, CPU, cores, load, memory, disks, network, GPU, headroom; processes with --procs.",
                usage: "fleetbar status [--host NAME]... [--procs] [--refresh] [--max-age SECONDS]",
                parameters: [
                    FleetParameter(name: "--host", type: "string", description: "Only this host, by name or ssh destination (`fleetbar hosts` lists them).", repeatable: true),
                    FleetParameter(name: "--procs", type: "boolean", description: "Add the busiest processes. The app lists them only while its popover is open, so this may run one round (at most one per host every 5 s)."),
                    FleetParameter(name: "--refresh", type: "boolean", description: "Ask the app to sample the hosts now (at most one round per host every 5 s), then answer."),
                    maxAgeParameter,
                ],
                exitCodes: Dictionary(uniqueKeysWithValues: [
                    entry(.success, "The snapshot."),
                    entry(.generalError, "hosts.json or the app's answer could not be read.", codes: ["HOSTS_FILE_UNREADABLE", "APP_REFUSED", "APP_ANSWER_UNREADABLE"]),
                    argument,
                    entry(.notFound, "A --host names no host.", codes: ["HOST_NOT_FOUND"]),
                    entry(.timeout, "The app did not answer in time.", retryable: true, codes: ["APP_TIMEOUT"]),
                    entry(.unavailable, "No host answered, or the app's socket could not be reached; on a server, the owner's Mac is not connected for --refresh or a host other than this one.", retryable: true, codes: ["ALL_HOSTS_UNREACHABLE", "APP_UNREACHABLE", "MAC_NOT_CONNECTED", "SELF_UNREADABLE"]),
                ]),
                outputSchema: FleetSchemas.snapshot,
                examples: ["fleetbar status", "fleetbar status --json --host build-vm --refresh", "fleetbar status --procs --host \"Build VM\""]
            )
        case .pick:
            return FleetCommandEntry(
                name: "pick",
                description: "The reachable, fresh host with the most headroom that fits a job. Hosts rank by not busy, then free cores (logical CPUs less the 1-minute load), then available memory.",
                usage: "fleetbar pick [--cores N] [--memory SIZE] [--disk SIZE] [--only A,B]... [--exclude NAME]... [--refresh] [--max-age SECONDS]",
                parameters: [
                    FleetParameter(name: "--cores", type: "number", description: "Free cores the job needs."),
                    FleetParameter(name: "--memory", type: "size", description: "Available memory the job needs, such as 8G."),
                    FleetParameter(name: "--disk", type: "size", description: "Free space the job needs on one disk, such as 20G."),
                    FleetParameter(name: "--only", type: "string", description: "Choose among these hosts only (names or ssh destinations, commas allowed).", repeatable: true),
                    FleetParameter(name: "--exclude", type: "string", description: "Never choose these hosts (commas allowed).", repeatable: true),
                    FleetParameter(name: "--refresh", type: "boolean", description: "Ask the app to sample the hosts now first."),
                    maxAgeParameter,
                ],
                exitCodes: Dictionary(uniqueKeysWithValues: [
                    entry(.success, "A host fits: data.best."),
                    entry(.generalError, "hosts.json or the app's answer could not be read.", codes: ["HOSTS_FILE_UNREADABLE", "APP_REFUSED", "APP_ANSWER_UNREADABLE"]),
                    argument,
                    entry(.precondition, "No host fits now; data.candidates says why. The hosts' state changes, so trying again later may succeed.", retryable: true, codes: ["NO_HOST_FITS"]),
                    entry(.notFound, "An --only or --exclude names no host.", codes: ["HOST_NOT_FOUND"]),
                    entry(.timeout, "The app did not answer in time.", retryable: true, codes: ["APP_TIMEOUT"]),
                    entry(.unavailable, "No host to choose from answered, or the app's socket could not be reached; on a server, the owner's Mac is not connected for --refresh or --only another host.", retryable: true, codes: ["ALL_HOSTS_UNREACHABLE", "APP_UNREACHABLE", "MAC_NOT_CONNECTED", "SELF_UNREADABLE"]),
                ]),
                outputSchema: FleetSchemas.pick,
                examples: ["fleetbar pick --cores 4 --memory 8G --json", "fleetbar pick --disk 20G --exclude \"This Mac\"", "fleetbar pick --only build-vm,studio-mac --refresh"]
            )
        case .hosts:
            return FleetCommandEntry(
                name: "hosts",
                description: "The configured hosts: the names --host, --only and --exclude take, with their ssh destinations, kinds, sources and agents.",
                usage: "fleetbar hosts",
                parameters: [],
                exitCodes: Dictionary(uniqueKeysWithValues: [
                    entry(.success, "The hosts."),
                    entry(.generalError, "hosts.json could not be read.", codes: ["HOSTS_FILE_UNREADABLE"]),
                    argument,
                ]),
                outputSchema: FleetSchemas.hosts,
                examples: ["fleetbar hosts", "fleetbar hosts --json"]
            )
        case .doctor:
            return FleetCommandEntry(
                name: "doctor",
                description: "Whether fleetbar can be relied on: the app and its socket, the versions, each host's answer, freshness and agent, and the setup that is missing.",
                usage: "fleetbar doctor [--max-age SECONDS]",
                parameters: [maxAgeParameter],
                exitCodes: Dictionary(uniqueKeysWithValues: [
                    entry(.success, "Healthy."),
                    argument,
                    entry(.precondition, "Something is missing or a host is not answering; data.problems lists each with a hint.", codes: ["CLI_NOT_INSTALLED", "CLI_NOT_ON_PATH", "HOST_UNREACHABLE", "HOST_STALE", "HOSTS_FILE_UNREADABLE", "APP_ANSWER_UNREADABLE"]),
                    entry(.unavailable, "The app is not running or not answering (on a server: the owner's Mac is not connected); start it first.", codes: ["APP_NOT_RUNNING", "APP_TIMEOUT", "APP_UNREACHABLE", "MAC_NOT_CONNECTED"]),
                ]),
                outputSchema: FleetSchemas.doctor,
                examples: ["fleetbar doctor", "fleetbar doctor --json"]
            )
        }
    }

    static var manifest: FleetManifestData {
        let commands = FleetCommand.allCases.map { entry(for: $0) }
        var exitCodes = Dictionary(uniqueKeysWithValues: [
            entry(.success, "The command did what it says."),
            entry(.generalError, "Something failed that has no more specific code."),
            entry(.argError, "The command line is wrong; nothing ran."),
            entry(.precondition, "A condition does not hold: no host fits (pick), or setup is missing (doctor).", retryable: true),
            entry(.notFound, "A host name is not in hosts.json."),
            entry(.timeout, "The app did not answer in time.", retryable: true),
            entry(.unavailable, "The app or every host is not answering.", retryable: true),
        ])
        // Each exit lists every error code any command gives with it.
        for command in commands {
            for (code, exit) in command.exitCodes.sorted(by: { Int($0.key)! < Int($1.key)! }) {
                for errorCode in exit.errorCodes where exitCodes[code]?.errorCodes.contains(errorCode) == false {
                    exitCodes[code]?.errorCodes.append(errorCode)
                }
            }
        }
        return FleetManifestData(
            description: description,
            globalFlags: globalFlags,
            exitCodes: exitCodes,
            envelope: FleetSchemas.envelope,
            commands: Dictionary(uniqueKeysWithValues: commands.map { ($0.name, $0) })
        )
    }
}

/// `--help`'s text, short: what each command does, its flags, its exit
/// codes and a few examples to copy.
enum FleetHelp {
    static func text(for command: FleetCommand?) -> String {
        guard let command else { return root }
        let entry = FleetManifest.entry(for: command)
        var text = "\(entry.usage)\n\n\(entry.description)\nRead-only; JSON when stdout is not a terminal (--format json|table, --json).\n"
        if !entry.parameters.isEmpty {
            text += "\nFlags:\n"
            let width = entry.parameters.map { flagLabel($0).count }.max() ?? 0
            for parameter in entry.parameters {
                text += "  " + FleetText.padded(flagLabel(parameter), to: width + 2) + parameter.description + "\n"
            }
        }
        text += "\nExit codes:\n"
        for (code, exit) in entry.exitCodes.sorted(by: { Int($0.key)! < Int($1.key)! }) {
            text += "  \(FleetText.padded(code, to: 3))\(exit.name): \(exit.description)\(exit.retryable ? " (retryable)" : "")\n"
        }
        text += "\nExamples:\n" + entry.examples.map { "  \($0)\n" }.joined()
        return text
    }

    static func flagLabel(_ parameter: FleetParameter) -> String {
        switch parameter.type {
        case "boolean": parameter.name
        case "size": parameter.name + " SIZE"
        case "number": parameter.name == "--max-age" ? "--max-age SECONDS" : parameter.name + " N"
        default: parameter.name + " NAME"
        }
    }

    static var root: String {
        """
        fleetbar \(FleetBarVersion.current): where to run work. The owner's Mac and the hosts it reaches over
        SSH, as the FleetBar app reads them. On one of those servers fleetbar answers from what the
        Mac last sent (source fleet) and reads its own host itself (source self).
        Read-only: no auth, no write path.

        Usage: fleetbar <command> [flags]      JSON when stdout is not a terminal

        Commands:
          status   every host's latest reading: freshness, CPU, load, memory, disks, headroom
          pick     the host with the most headroom that fits a job (data.best)
          hosts    the configured hosts: the names --host and --only take
          doctor   is the app running and answering, versions, hosts, missing setup

        Flags: --format json|table, --json, --help, --version, --schema (machine-readable)
        `fleetbar <command> --help` shows a command's flags.

        Exit codes: 0 ok, 1 error, 2 bad arguments (nothing ran), 4 no host fits or setup
        missing (retry later), 5 unknown host, 10 timeout, 12 app, Mac or hosts unavailable.

        Examples:
          fleetbar doctor
          fleetbar pick --cores 4 --memory 8G --json
          fleetbar status --host build-vm --refresh

        """
    }
}

/// A JSON value, for the schemas `--schema` prints.
indirect enum JSONValue: Encodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// JSON Schemas (draft-07) of each command's data. They describe the
/// fields; new fields may appear within schema version 1.
enum FleetSchemas {
    static func type(_ name: String, _ description: String? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string(name)]
        if let description { schema["description"] = .string(description) }
        return .object(schema)
    }

    static func nullable(_ name: String, _ description: String? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .array([.string(name), .string("null")])]
        if let description { schema["description"] = .string(description) }
        return .object(schema)
    }

    static func values(_ values: [String], nullable: Bool = false) -> JSONValue {
        .object(["enum": .array(values.map(JSONValue.string) + (nullable ? [.null] : []))])
    }

    static func array(_ items: JSONValue) -> JSONValue {
        .object(["type": .string("array"), "items": items])
    }

    static func object(_ properties: [String: JSONValue], required: [String] = [], description: String? = nil) -> JSONValue {
        var schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        if let description { schema["description"] = .string(description) }
        return .object(schema)
    }

    static let date = JSONValue.object(["type": .string("string"), "format": .string("date-time")])
    static let kind = values(["local", "linux", "macos"])
    static let source = values(["native", "agent", "machinestatus", "oneshot", "self", "fleet"])

    static let agent = object([
        "state": values(["checking", "inUse", "installing", "failed", "unsupported", "off"]),
        "version": type("string"),
        "cli": type("string", "fleetbar's version on the server, for its own agents."),
        "skill": type("string", "The fleetbar skill's version in the server's skill folders."),
        "problem": type("string", "Why fleetbar or its skill could not be installed there."),
        "recorder": recorder,
    ], required: ["state"], description: "A server's FleetBar agent.")

    static let recorder = object([
        "state": values(["running", "stopped", "off", "unsupported", "failed"]),
        "version": type("string", "The agent version the recorder runs."),
        "newestAgeSeconds": type("number", "Seconds from its newest ten-minute bucket's end to now. FleetBar asks the recorder on connect, once the ten minutes after are over, then hourly, so this grows between its checks: read it with checkedAgeSeconds."),
        "checkedAgeSeconds": type("number", "Seconds since FleetBar last heard from the recorder."),
        "problem": type("string", "Why it could not be installed or started."),
    ], required: ["state"], description: "The recorder FleetBar runs on the server while the Mac is away.")

    static let headroom = object([
        "freeCores": type("number", "Logical CPUs less the 1-minute load, at least 0."),
        "availableMemoryBytes": type("integer"),
        "busy": type("boolean", "Load of 0.9 per core or more, under a tenth of memory available, or memory pressure."),
    ], required: ["availableMemoryBytes", "busy"])

    static let host = object([
        "name": type("string"),
        "ssh": type("string", "The ssh destination; absent for this Mac."),
        "kind": kind,
        "release": type("string"),
        "reachable": type("boolean"),
        "consecutiveFailures": type("integer"),
        "source": source,
        "sampledAt": date,
        "ageSeconds": type("number"),
        "stale": type("boolean"),
        "cpu": object([
            "percent": type("number"), "user": type("number"), "system": type("number"),
            "idle": type("number"), "iowait": type("number"),
        ], required: ["percent", "idle"]),
        "cores": object([
            "logical": type("integer"),
            "kinds": array(object(["kind": type("string"), "count": type("integer")], required: ["kind", "count"])),
        ], required: ["logical"]),
        "load": object([
            "one": type("number"), "five": type("number"), "fifteen": type("number"), "perCore": type("number"),
        ], required: ["one", "five", "fifteen"]),
        "memory": object([
            "totalBytes": type("integer"), "usedBytes": type("integer", "Absent for a host whose reading came from the owner's Mac to a server (source fleet)."),
            "availableBytes": type("integer"), "swapUsedBytes": type("integer"), "swapTotalBytes": type("integer"),
            "pressure": values(["normal", "warning", "critical"]),
        ], required: ["totalBytes", "availableBytes", "swapUsedBytes", "swapTotalBytes"]),
        "disks": array(object(["mount": type("string"), "totalBytes": type("integer"), "freeBytes": type("integer")], required: ["mount", "totalBytes", "freeBytes"])),
        "network": object(["rxBytesPerSecond": type("integer"), "txBytesPerSecond": type("integer")], required: ["rxBytesPerSecond", "txBytesPerSecond"]),
        "gpu": object(["percent": type("number")], required: ["percent"]),
        "processes": array(object([
            "pid": type("integer"), "name": type("string"), "user": type("string"),
            "cpuPercent": type("number", "Share of one core."), "rssBytes": type("integer"),
        ], required: ["pid", "name", "user", "cpuPercent"])),
        "processScope": values(["all", "user"]),
        "headroom": headroom,
        "agent": agent,
        "connectivity": object([
            "path": values(["satisfied", "unsatisfied", "requiresConnection"]),
            "interface": values(["wifi", "wiredEthernet", "cellular", "other"]),
            "changedAt": date,
            "lastRound": values(["up", "down", "unknown"]),
        ], required: ["lastRound"], description: "This Mac's own connection (the local host, from the running app): the network path macOS reports and whether its latest round got out. up: the path was there and a server answered (or there is no server); down: no path, or no server answered, also when every server is down at once; unknown: no path yet, or no server round since a resume or a path change."),
    ], required: ["name", "reachable", "consecutiveFailures", "source", "stale"])

    static let snapshot = object([
        "schemaVersion": type("integer"),
        "generatedAt": date,
        "appRunning": type("boolean", "False: fleetbar sampled every host once itself (source oneshot); on a server, the owner's Mac is not connected."),
        "maxAgeSeconds": type("number"),
        "appVersion": type("string"),
        "hosts": array(host),
    ], required: ["schemaVersion", "generatedAt", "appRunning", "maxAgeSeconds", "hosts"])

    static let candidate = object([
        "name": type("string"),
        "ssh": type("string", "Where to run the work; absent for this Mac."),
        "kind": kind,
        "considered": type("boolean", "Listed, reachable and fresh."),
        "fits": type("boolean"),
        "rank": type("integer", "1 for data.best; absent when it does not fit."),
        "reasons": array(values(["excluded", "notListed", "unreachable", "stale", "cores", "memory", "disk"])),
        "headroom": headroom,
        "logicalCores": type("integer"),
        "loadFive": type("number"),
        "maxDiskFreeBytes": type("integer"),
        "maxDiskMount": type("string"),
        "ageSeconds": type("number"),
        "source": source,
    ], required: ["name", "considered", "fits", "reasons"])

    static let pick = object([
        "generatedAt": date,
        "appRunning": type("boolean"),
        "maxAgeSeconds": type("number"),
        "requirements": object([
            "cores": type("number"), "memoryBytes": type("integer"), "diskBytes": type("integer"),
            "only": array(type("string")), "exclude": array(type("string")),
        ], required: ["only", "exclude"]),
        "best": .object(["oneOf": .array([candidate, .object(["type": .string("null")])]), "description": .string("The host to run the work on; null when none fits.")]),
        "candidates": array(candidate),
    ], required: ["generatedAt", "appRunning", "maxAgeSeconds", "requirements", "candidates"])

    static let hosts = object([
        "appRunning": type("boolean"),
        "hosts": array(object([
            "name": type("string", "What --host, --only and --exclude take."),
            "ssh": type("string"),
            "kind": kind,
            "source": source,
            "reachable": type("boolean"),
            "agent": agent,
        ], required: ["name"])),
    ], required: ["appRunning", "hosts"])

    static let doctor = object([
        "healthy": type("boolean"),
        "app": object(["running": type("boolean"), "socketPath": type("string"), "version": type("string")], required: ["running", "socketPath"]),
        "cli": object(["version": type("string"), "installedPath": type("string"), "linked": type("boolean"), "onPath": type("boolean")], required: ["version", "installedPath", "linked", "onPath"]),
        "agentVersion": type("string"),
        "hosts": array(object([
            "name": type("string"), "kind": kind, "reachable": type("boolean"), "stale": type("boolean"),
            "ageSeconds": type("number"), "source": source, "agent": agent,
        ], required: ["name"])),
        "problems": array(object([
            "code": type("string"), "severity": values(["error", "warning"]), "message": type("string"), "hint": type("string"),
        ], required: ["code", "severity", "message"])),
        "server": object([
            "name": type("string", "This host's name in FleetBar, or its hostname while the Mac is not connected."),
            "connected": type("boolean", "The owner's Mac has this host's agent running and is sending the fleet's snapshot."),
            "snapshotAgeSeconds": type("number"),
            "intervalSeconds": type("number"),
            "skills": array(object(["path": type("string"), "version": type("string")], required: ["path"])),
            "recorder": recorder,
        ], required: ["name", "connected", "skills"], description: "On a server only."),
    ], required: ["healthy", "app", "cli", "agentVersion", "hosts", "problems"])

    static let envelope = object([
        "ok": type("boolean"),
        "data": .object(["description": .string("The command's data (see its outputSchema); null on most failures.")]),
        "error": .object(["oneOf": .array([
            .object(["type": .string("null")]),
            object([
                "code": .object(["type": .string("string"), "pattern": .string("^[A-Z][A-Z0-9_]+$")]),
                "message": type("string"),
                "retryable": type("boolean"),
                "retryAfterMs": type("integer"),
                "hint": type("string"),
                "phase": values(["validation"]),
            ], required: ["code", "message", "retryable"]),
        ])]),
        "warnings": array(object(["code": type("string"), "message": type("string"), "hint": type("string")], required: ["code", "message"])),
        "meta": object([
            "tool": type("string"), "version": type("string"), "schemaVersion": type("integer"),
            "command": type("string"), "exitCode": type("integer"), "durationMs": type("integer"),
            "help": type("boolean"), "schemaRef": type("string"),
        ], required: ["tool", "version", "schemaVersion", "exitCode", "durationMs"]),
    ], required: ["ok", "data", "error", "warnings", "meta"])
}
