import Foundation

/// The agent-facing command line. Any of these runs, prints and exits
/// without starting the menu bar app.
public enum CLICommand: Sendable, Equatable {
    case addHost(HostEntry)
    case removeHost(String)
    case listHosts
    case json
    case help

    public enum Parsed: Sendable, Equatable {
        /// No FleetBar flag: start the menu bar app.
        case app
        case command(CLICommand)
        case invalid(String)
    }

    public static let usage = """
    Usage:
      FleetBar                          start the menu bar app
      FleetBar --add-host "NAME=ALIAS"  monitor the ssh alias ALIAS as NAME
      FleetBar --remove-host NAME       stop monitoring NAME
      FleetBar --list-hosts             print NAME<TAB>local or NAME<TAB>ssh:ALIAS
      FleetBar --json                   sample every host twice and print a JSON array
    Hosts are kept in ~/Library/Application Support/FleetBar/hosts.json.
    """

    /// Reads `arguments` (without the program name). Launch Services and
    /// Xcode pass single-dash flags of their own, so only `--` flags (and
    /// -h) select the command line; anything else starts the app.
    public static func parse(_ arguments: [String]) -> Parsed {
        guard arguments.contains(where: { $0.hasPrefix("--") || $0 == "-h" }) else { return .app }
        var rest = arguments[...]
        guard let flag = rest.popFirst() else { return .app }
        let (name, inlineValue) = splitFlag(flag)

        func value() -> String? {
            inlineValue ?? rest.popFirst()
        }

        let command: CLICommand
        switch name {
        case "--add-host":
            guard let text = value() else { return .invalid("--add-host needs NAME=ALIAS") }
            do {
                command = try .addHost(HostList.parseAssignment(text))
            } catch {
                return .invalid(error.description)
            }
        case "--remove-host":
            guard let text = value(), !text.isEmpty else { return .invalid("--remove-host needs NAME") }
            command = .removeHost(text)
        case "--list-hosts" where inlineValue == nil:
            command = .listHosts
        case "--json" where inlineValue == nil:
            command = .json
        case "--help" where inlineValue == nil, "-h":
            command = .help
        default:
            return .invalid("unknown option \(flag)")
        }
        guard rest.isEmpty else {
            return .invalid("unexpected argument \(rest.first ?? "")")
        }
        return .command(command)
    }

    /// `--flag=value` or `--flag`.
    private static func splitFlag(_ flag: String) -> (String, String?) {
        guard flag.hasPrefix("--"), let equals = flag.firstIndex(of: "=") else { return (flag, nil) }
        return (String(flag[..<equals]), String(flag[flag.index(after: equals)...]))
    }
}
