import Foundation

/// The agent-facing command line. Any of these runs, prints and exits
/// without starting the menu bar app.
public enum CLICommand: Sendable, Equatable {
    case addHost(HostEntry)
    case removeHost(String)
    case listHosts
    /// `fleetbar …`: status, pick, hosts, doctor and their help, version
    /// and schema, read by `FleetCLI.parse`.
    case fleet([String])
    /// Run the host loops headless with the popover held open or closed,
    /// or one host's detail window held visible, then report FleetBar's
    /// own CPU time, its children's and wake-ups.
    /// `agents: false` reads every server with MachineStatus's commands
    /// alone, for comparing the two.
    case bench(BenchMode, seconds: Int, agents: Bool = true)
    /// Draw the popover's cards and the detail window with sample data
    /// into PNG files in a directory.
    case renderScreenshots(String)
    /// Start the app, open its own popover and a detail window, and check
    /// and capture the real windows into a directory: every pane, or only
    /// `pane` (a module's name) over every range.
    case checkWindows(String, popoverOnly: Bool, pane: String? = nil)
    case help

    /// The detail panes `--check-windows --pane` takes.
    public static let checkPanes = ["cpu", "gpu", "memory", "disk", "network", "sensors", "battery"]

    /// The longest `--bench` run: a day.
    public static let benchLimit = 86_400

    /// What `--bench` holds on screen.
    public enum BenchMode: Sendable, Equatable {
        case closed
        case open
        /// The popover closed and this host's detail window visible.
        case detail(host: String)
    }

    public enum Parsed: Sendable, Equatable {
        /// No FleetBar flag: start the menu bar app.
        case app
        case command(CLICommand)
        case invalid(String)
    }

    public static let usage = """
    Usage:
      fleetbar status|pick|hosts|doctor …  the agents' CLI (`fleetbar --help`; it is the app's
                                        Contents/Helpers/fleetbar, and this binary answers it too)
      FleetBar                          start the menu bar app
      FleetBar --add-host "NAME=ALIAS"  monitor the ssh alias ALIAS as NAME
      FleetBar --remove-host NAME       stop monitoring NAME
      FleetBar --list-hosts             print NAME<TAB>local or NAME<TAB>ssh:ALIAS
      FleetBar --bench open|closed SECONDS [--no-agent]
      FleetBar --bench detail SECONDS --host NAME [--no-agent]
                                        run the host loops headless with the popover open or
                                        closed, or NAME's detail window visible, on ssh
                                        connections of their own, then print FleetBar's CPU
                                        time and wake-ups, its ssh masters' and each
                                        server's CPU for the connection; --no-agent reads
                                        the servers with MachineStatus's commands only
      FleetBar --render-screenshots DIR draw the cards and the detail window with sample
                                        hosts into PNG files in DIR
      FleetBar --check-windows DIR [--popover-only | --pane MODULE]
                                        start the app, open its popover (and a detail window
                                        per kind of host at every pane, or at MODULE's pane
                                        over every range), log their sizes and where the
                                        sections line up, save PNGs of them (real hosts) in
                                        DIR; exit 1 if one is collapsed, misaligned or shows
                                        no data, 2 if one does not open, 4 if one hangs the
                                        app (sampled into DIR)
    Hosts are kept in ~/Library/Application Support/FleetBar/hosts.json.
    """

    /// Reads `arguments` (without the program name). `status` and `pick`
    /// as the first argument select those commands. Launch Services and
    /// Xcode pass single-dash flags of their own, so otherwise only `--`
    /// flags (and -h) select the command line and anything else starts
    /// the app, unless the program was started as `fleetbar` (the CLI's
    /// link), which never starts the app.
    public static func parse(_ arguments: [String], invokedAs program: String? = nil) -> Parsed {
        let asCLI = program.map { ($0 as NSString).lastPathComponent == "fleetbar" } ?? false
        if asCLI || arguments.first.map({ FleetCommand(rawValue: $0) != nil || $0 == "help" }) == true {
            return .command(.fleet(arguments))
        }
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
        case "--json":
            return .invalid("--json is now `status --json`")
        case "--bench":
            guard let state = value(), ["open", "closed", "detail"].contains(state) else {
                return .invalid("--bench needs open, closed or detail, then SECONDS")
            }
            guard let text = rest.popFirst(), let seconds = Int(text), (1 ... benchLimit).contains(seconds) else {
                return .invalid("--bench needs SECONDS from 1 to \(benchLimit)")
            }
            let mode: BenchMode
            switch state {
            case "open":
                mode = .open
            case "closed":
                mode = .closed
            default:
                guard let hostFlag = rest.popFirst() else { return .invalid("--bench detail needs --host NAME") }
                let (hostName, inlineHost) = splitFlag(hostFlag)
                guard hostName == "--host", let host = inlineHost ?? rest.popFirst(), !host.isEmpty else {
                    return .invalid("--bench detail needs --host NAME")
                }
                mode = .detail(host: host)
            }
            var agents = true
            if rest.first == "--no-agent" {
                rest.removeFirst()
                agents = false
            }
            command = .bench(mode, seconds: seconds, agents: agents)
        case "--render-screenshots":
            guard let directory = value(), !directory.isEmpty else { return .invalid("--render-screenshots needs DIR") }
            command = .renderScreenshots(directory)
        case "--check-windows":
            guard let directory = value(), !directory.isEmpty, !directory.hasPrefix("--") else { return .invalid("--check-windows needs DIR") }
            var popoverOnly = false
            var pane: String?
            if rest.first == "--popover-only" {
                rest.removeFirst()
                popoverOnly = true
            } else if let next = rest.first, splitFlag(next).0 == "--pane" {
                rest.removeFirst()
                guard let module = splitFlag(next).1 ?? rest.popFirst(), checkPanes.contains(module) else {
                    return .invalid("--pane needs one of \(checkPanes.joined(separator: ", "))")
                }
                pane = module
            }
            command = .checkWindows(directory, popoverOnly: popoverOnly, pane: pane)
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
