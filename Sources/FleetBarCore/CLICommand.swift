import Foundation

/// The agent-facing command line. Any of these runs, prints and exits
/// without starting the menu bar app.
public enum CLICommand: Sendable, Equatable {
    case addHost(HostEntry)
    case removeHost(String)
    case listHosts
    /// `fleetbar status`: the running app's snapshot of every host.
    case status(StatusOptions)
    /// `fleetbar pick`: the host with the most headroom that fits.
    case pick(PickOptions)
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
    /// and capture the real windows into a directory.
    case checkWindows(String, popoverOnly: Bool)
    case help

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
    Usage (as fleetbar, ~/.local/bin/fleetbar, or the app's binary):
      fleetbar status [--json] [--host NAME]... [--procs] [--refresh] [--max-age SECONDS]
                                        every host from the running app's snapshot (about
                                        10 ms; sampled once by itself when the app is not
                                        running): freshness, CPU, load, memory, disks,
                                        network, headroom; --procs adds the busiest
                                        processes, --refresh samples the hosts now first
      fleetbar pick [--json] [--cores N] [--memory SIZE] [--disk SIZE] [--only A,B]
                    [--exclude NAME]... [--refresh] [--max-age SECONDS]
                                        the reachable, fresh host with the most headroom
                                        that fits (SIZE: 8G, 512M, 1.5T); exit 0 when one
                                        fits, 3 when none does, 2 for a usage error
      Hosts are stale after --max-age seconds (default 120). See docs/agents.md.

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
      FleetBar --check-windows DIR [--popover-only]
                                        start the app, open its popover (and a detail window
                                        per kind of host at every pane), log their sizes and
                                        where the sections line up, save PNGs of them (real
                                        hosts) in DIR; exit 1 if one is collapsed, misaligned
                                        or shows no data, 2 if one does not open, 4 if one
                                        hangs the app (sampled into DIR)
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
        switch arguments.first {
        case "status": return parseStatus(arguments.dropFirst())
        case "pick": return parsePick(arguments.dropFirst())
        case "help" where arguments.count == 1: return .command(.help)
        default: break
        }
        if asCLI, arguments.isEmpty { return .command(.help) }
        guard arguments.contains(where: { $0.hasPrefix("--") || $0 == "-h" }) else {
            return asCLI ? .invalid("unknown command \(arguments.first ?? "")") : .app
        }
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
            if rest.first == "--popover-only" {
                rest.removeFirst()
                popoverOnly = true
            }
            command = .checkWindows(directory, popoverOnly: popoverOnly)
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

    static func parseStatus(_ arguments: ArraySlice<String>) -> Parsed {
        var options = StatusOptions()
        var rest = arguments
        while let argument = rest.popFirst() {
            let (name, inline) = splitFlag(argument)
            switch name {
            case "--json" where inline == nil: options.json = true
            case "--procs" where inline == nil: options.processes = true
            case "--refresh" where inline == nil: options.refresh = true
            case "--host":
                guard let host = flagValue(inline, &rest) else { return .invalid("--host needs NAME") }
                options.hosts.append(host)
            case "--max-age":
                guard let seconds = maxAge(flagValue(inline, &rest)) else { return .invalid("--max-age needs SECONDS from 0 to 86400") }
                options.maxAge = seconds
            case "--help" where inline == nil, "-h":
                return .command(.help)
            default:
                return .invalid("unknown option \(argument) for status")
            }
        }
        return .command(.status(options))
    }

    static func parsePick(_ arguments: ArraySlice<String>) -> Parsed {
        var options = PickOptions()
        var rest = arguments
        while let argument = rest.popFirst() {
            let (name, inline) = splitFlag(argument)
            switch name {
            case "--json" where inline == nil: options.json = true
            case "--refresh" where inline == nil: options.refresh = true
            case "--cores":
                guard let text = flagValue(inline, &rest), let cores = Double(text), cores.isFinite, cores > 0, cores <= 4096 else {
                    return .invalid("--cores needs a number of cores above 0")
                }
                options.requirements.cores = cores
            case "--memory":
                guard let bytes = flagValue(inline, &rest).flatMap(Placement.parseSize), bytes > 0 else { return .invalid("--memory needs a SIZE such as 8G") }
                options.requirements.memoryBytes = bytes
            case "--disk":
                guard let bytes = flagValue(inline, &rest).flatMap(Placement.parseSize), bytes > 0 else { return .invalid("--disk needs a SIZE such as 20G") }
                options.requirements.diskBytes = bytes
            case "--only":
                guard let names = names(flagValue(inline, &rest)) else { return .invalid("--only needs NAME[,NAME…]") }
                options.requirements.only += names
            case "--exclude":
                guard let names = names(flagValue(inline, &rest)) else { return .invalid("--exclude needs NAME[,NAME…]") }
                options.requirements.exclude += names
            case "--max-age":
                guard let seconds = maxAge(flagValue(inline, &rest)) else { return .invalid("--max-age needs SECONDS from 0 to 86400") }
                options.maxAge = seconds
            case "--help" where inline == nil, "-h":
                return .command(.help)
            default:
                return .invalid("unknown option \(argument) for pick")
            }
        }
        return .command(.pick(options))
    }

    /// The flag's `=value` or the next argument, which may not be a flag.
    private static func flagValue(_ inline: String?, _ rest: inout ArraySlice<String>) -> String? {
        if let inline { return inline.isEmpty ? nil : inline }
        guard let next = rest.first, !next.hasPrefix("--") else { return nil }
        rest.removeFirst()
        return next.isEmpty ? nil : next
    }

    private static func maxAge(_ text: String?) -> Double? {
        guard let text, let seconds = Double(text), seconds.isFinite, seconds >= 0, seconds <= 86_400 else { return nil }
        return seconds
    }

    /// "A,B" into names, none empty.
    private static func names(_ text: String?) -> [String]? {
        guard let text else { return nil }
        let names = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty }) else { return nil }
        return names
    }

    /// `--flag=value` or `--flag`.
    private static func splitFlag(_ flag: String) -> (String, String?) {
        guard flag.hasPrefix("--"), let equals = flag.firstIndex(of: "=") else { return (flag, nil) }
        return (String(flag[..<equals]), String(flag[flag.index(after: equals)...]))
    }
}
