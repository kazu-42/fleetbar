#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension FleetCLI {
    /// Reads a command line strictly: every flag is known, every value is
    /// checked, nothing positional is left over, and a flag given twice is
    /// a mistake. A mistake is an ARG_ERROR before anything runs. The
    /// format flags (`--format json|table`, `--json`), `--help`, `--version`
    /// and `--schema` go anywhere; a command's own flags follow it.
    public static func parse(_ arguments: [String]) -> Swift.Result<FleetCall, FleetFailure> {
        var format: FleetFormat?
        var command: FleetCommand?
        var helpCommand = false
        var wantsHelp = false
        var wantsVersion = false
        var wantsSchema = false
        var rest: [String] = []
        var tokens = arguments[...]
        while let token = tokens.popFirst() {
            let (name, inline) = splitFlag(token)
            switch name {
            case "--json" where inline == nil:
                guard format == nil || format == .json else { return .failure(conflictingFormats()) }
                format = .json
            case "--format":
                guard let value = inline ?? tokens.popFirst(), let chosen = FleetFormat(rawValue: value) else {
                    return .failure(.argument("INVALID_VALUE", "--format takes json or table.", hint: "Use `--format json` (or `--json`) or `--format table`."))
                }
                guard format == nil || format == chosen else { return .failure(conflictingFormats()) }
                format = chosen
            case "--help" where inline == nil, "-h" where inline == nil:
                wantsHelp = true
            case "--version" where inline == nil, "-V" where inline == nil:
                wantsVersion = true
            case "--schema" where inline == nil, "--print-schema" where inline == nil:
                wantsSchema = true
            default:
                if command == nil, !helpCommand, !token.hasPrefix("-") {
                    if token == "help" {
                        helpCommand = true
                        continue
                    }
                    guard let named = FleetCommand(rawValue: token) else {
                        return .failure(.argument("UNKNOWN_COMMAND", "There is no command \"\(token)\".", hint: "Commands: \(FleetCommand.allCases.map(\.rawValue).joined(separator: ", ")). `\(tool) --help` lists them."))
                    }
                    command = named
                } else if helpCommand, command == nil, let named = FleetCommand(rawValue: token) {
                    command = named
                } else if command == nil {
                    return .failure(.argument(token.hasPrefix("-") ? "UNKNOWN_FLAG" : "UNEXPECTED_ARGUMENT", "\(token) is not a flag or command that comes before a command.", hint: "`\(tool) --help` lists the commands and their flags."))
                } else {
                    rest.append(token)
                }
            }
        }
        if wantsVersion { return .success(FleetCall(.version, format: format)) }
        if wantsHelp || helpCommand { return .success(FleetCall(.help(command), format: format)) }
        if wantsSchema { return .success(FleetCall(.schema(command), format: format)) }
        guard let command else {
            // A bare `fleetbar` is the usual first probe: root help, exit 0.
            return .success(FleetCall(.help(nil), format: format))
        }
        return parseCommand(command, rest).map { FleetCall($0, format: format) }
    }

    /// The command a command line names, read even when the rest of it is
    /// wrong, for its error's `meta.command`.
    static func commandHint(_ arguments: [String]) -> FleetCommand? {
        arguments.lazy.compactMap { FleetCommand(rawValue: $0) }.first
    }

    /// The format a command line asked for, read even when the rest of it
    /// is wrong, so its error comes in the format it asked for.
    static func formatHint(_ arguments: [String]) -> FleetFormat? {
        var tokens = arguments[...]
        while let token = tokens.popFirst() {
            let (name, inline) = splitFlag(token)
            if name == "--json", inline == nil { return .json }
            if name == "--format", let value = inline ?? tokens.popFirst() { return FleetFormat(rawValue: value) }
        }
        return nil
    }

    private static func conflictingFormats() -> FleetFailure {
        .argument("CONFLICTING_FLAGS", "The format was given twice, differently.", hint: "Give one of `--json`, `--format json` or `--format table`.")
    }

    private static func parseCommand(_ command: FleetCommand, _ arguments: [String]) -> Swift.Result<FleetInvocation, FleetFailure> {
        var flags = Flags(command: command, tokens: arguments[...])
        switch command {
        case .status:
            var options = StatusOptions()
            while let flag = flags.next() {
                switch flag {
                case "--host":
                    guard let host = flags.value(flag) else { return .failure(flags.failure!) }
                    options.hosts.append(host)
                case "--procs":
                    guard flags.once(flag) else { return .failure(flags.failure!) }
                    options.processes = true
                case "--refresh":
                    guard flags.once(flag) else { return .failure(flags.failure!) }
                    options.refresh = true
                case "--max-age":
                    guard flags.once(flag), let seconds = flags.maxAge(flag) else { return .failure(flags.failure!) }
                    options.maxAge = seconds
                default:
                    return .failure(flags.failure ?? flags.unknown(flag))
                }
            }
            if let failure = flags.failure { return .failure(failure) }
            return .success(.status(options))
        case .pick:
            var options = PickOptions()
            while let flag = flags.next() {
                switch flag {
                case "--cores":
                    guard flags.once(flag), let text = flags.value(flag) else { return .failure(flags.failure!) }
                    guard let cores = Double(text), cores.isFinite, cores > 0, cores <= 4096, text.allSatisfy({ $0.isNumber || $0 == "." }) else {
                        return .failure(.argument("INVALID_VALUE", "--cores takes a number of cores above 0, such as 4 or 0.5; got \"\(text)\".", hint: "`\(tool) pick --cores 4`"))
                    }
                    options.requirements.cores = cores
                case "--memory", "--disk":
                    guard flags.once(flag), let text = flags.value(flag) else { return .failure(flags.failure!) }
                    guard let bytes = Placement.parseSize(text), bytes > 0 else {
                        return .failure(.argument("INVALID_VALUE", "\(flag) takes a size such as 8G, 512M or 1.5T (powers of 1024); got \"\(text)\".", hint: "`\(tool) pick \(flag) 8G`"))
                    }
                    if flag == "--memory" { options.requirements.memoryBytes = bytes } else { options.requirements.diskBytes = bytes }
                case "--only", "--exclude":
                    guard let text = flags.value(flag) else { return .failure(flags.failure!) }
                    let names = text.split(separator: ",", omittingEmptySubsequences: false).map { FleetText.trimmed($0) }
                    guard names.allSatisfy({ !$0.isEmpty }) else {
                        return .failure(.argument("INVALID_VALUE", "\(flag) takes host names separated by commas; got \"\(text)\".", hint: "`\(tool) hosts` lists the names."))
                    }
                    if flag == "--only" { options.requirements.only += names } else { options.requirements.exclude += names }
                case "--refresh":
                    guard flags.once(flag) else { return .failure(flags.failure!) }
                    options.refresh = true
                case "--max-age":
                    guard flags.once(flag), let seconds = flags.maxAge(flag) else { return .failure(flags.failure!) }
                    options.maxAge = seconds
                default:
                    return .failure(flags.failure ?? flags.unknown(flag))
                }
            }
            if let failure = flags.failure { return .failure(failure) }
            return .success(.pick(options))
        case .hosts:
            if let flag = flags.next() { return .failure(flags.failure ?? flags.unknown(flag)) }
            if let failure = flags.failure { return .failure(failure) }
            return .success(.hosts)
        case .doctor:
            var maxAge = FleetSnapshot.defaultMaxAge
            while let flag = flags.next() {
                switch flag {
                case "--max-age":
                    guard flags.once(flag), let seconds = flags.maxAge(flag) else { return .failure(flags.failure!) }
                    maxAge = seconds
                default:
                    return .failure(flags.failure ?? flags.unknown(flag))
                }
            }
            if let failure = flags.failure { return .failure(failure) }
            return .success(.doctor(maxAge: maxAge))
        }
    }

    /// `--flag=value` or `--flag`.
    static func splitFlag(_ token: String) -> (String, String?) {
        guard token.hasPrefix("--"), let equals = token.firstIndex(of: "=") else { return (token, nil) }
        return (String(token[..<equals]), String(token[token.index(after: equals)...]))
    }

    /// A command's flags, one at a time, with the first mistake kept.
    private struct Flags {
        let command: FleetCommand
        var tokens: ArraySlice<String>
        var inline: String?
        var seen: Set<String> = []
        var failure: FleetFailure?

        /// The next flag, or nil at the end (or at a stray argument, which
        /// becomes the failure).
        mutating func next() -> String? {
            guard failure == nil, let token = tokens.popFirst() else { return nil }
            guard token.hasPrefix("--") else {
                failure = .argument("UNEXPECTED_ARGUMENT", "\(command.rawValue) takes no argument \"\(token)\".", hint: "`\(FleetCLI.tool) \(command.rawValue) --help` lists its flags.")
                return nil
            }
            let (name, value) = FleetCLI.splitFlag(token)
            inline = value
            return name
        }

        /// The flag's value: `=value` or the next argument, never a flag.
        mutating func value(_ flag: String) -> String? {
            if let inline {
                self.inline = nil
                if !inline.isEmpty { return inline }
            } else if let next = tokens.first, !next.hasPrefix("--"), !next.isEmpty {
                tokens.removeFirst()
                return next
            }
            failure = .argument("MISSING_VALUE", "\(flag) needs a value.", hint: "`\(FleetCLI.tool) \(command.rawValue) --help` shows it.")
            return nil
        }

        /// False for a flag given twice, or a switch given a value.
        mutating func once(_ flag: String) -> Bool {
            guard seen.insert(flag).inserted else {
                failure = .argument("DUPLICATE_FLAG", "\(flag) was given twice.", hint: "Give it once.")
                return false
            }
            if ["--procs", "--refresh"].contains(flag), inline != nil {
                failure = .argument("INVALID_VALUE", "\(flag) takes no value.", hint: "Write `\(flag)` alone.")
                return false
            }
            return true
        }

        mutating func maxAge(_ flag: String) -> Double? {
            guard let text = value(flag) else { return nil }
            guard let seconds = Double(text), seconds.isFinite, seconds >= 0, seconds <= 86_400, text.allSatisfy({ $0.isNumber || $0 == "." }) else {
                failure = .argument("INVALID_VALUE", "\(flag) takes seconds from 0 to 86400; got \"\(text)\".", hint: "`--max-age 60`")
                return nil
            }
            return seconds
        }

        func unknown(_ flag: String) -> FleetFailure {
            .argument("UNKNOWN_FLAG", "\(command.rawValue) has no flag \(flag).", hint: "`\(FleetCLI.tool) \(command.rawValue) --help` lists its flags.")
        }
    }
}
