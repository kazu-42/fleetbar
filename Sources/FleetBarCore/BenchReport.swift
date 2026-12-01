import Foundation

/// What `FleetBar --bench` prints: the cost of the host loops to FleetBar
/// over one measured window, with the popover held open or closed.
public struct BenchReport: Sendable, Equatable {
    public struct Host: Sendable, Equatable {
        public var name: String
        public var isLocal: Bool
        public var rounds: Int
        public var readings: Int
        public var failures: Int
        /// How a server was read at the end ("agent 1.0.0", "MachineStatus").
        public var path: String?

        public init(name: String, isLocal: Bool, rounds: Int, readings: Int, failures: Int, path: String? = nil) {
            self.name = name
            self.isLocal = isLocal
            self.rounds = rounds
            self.readings = readings
            self.failures = failures
            self.path = path
        }
    }

    /// What one server spent on FleetBar's connection over the window: the
    /// sshd process serving it and everything under it (the agent, or each
    /// round's shell and commands).
    public struct Remote: Sendable, Equatable {
        public var name: String
        /// nil when it could not be read (no agent installed to read it with).
        public var seconds: Double?
        public var rounds: Int

        public init(name: String, seconds: Double?, rounds: Int) {
            self.name = name
            self.seconds = seconds
            self.rounds = rounds
        }
    }

    public var mode: CLICommand.BenchMode
    /// Seconds between a healthy host's rounds while it is looked at, and
    /// while it is not.
    public var openInterval: Double
    public var closedInterval: Double
    public var lowPowerMode: Bool
    /// Seconds until every host had a round past its baseline; not measured.
    public var warmup: Double
    /// Seconds measured.
    public var window: Double
    /// What FleetBar used over the window.
    public var usage: ResourceUsage
    /// Processes FleetBar started over the window (sh, ssh, ps, …).
    public var processesStarted: Int
    public var hosts: [Host]
    /// The ssh master connections of the servers, summed; nil without any.
    public var masters: ResourceUsage?
    public var remotes: [Remote]
    /// The history written over the window, to a scratch folder.
    public var history: HistoryStore.Statistics?

    public init(
        mode: CLICommand.BenchMode,
        openInterval: Double,
        closedInterval: Double,
        lowPowerMode: Bool,
        warmup: Double,
        window: Double,
        usage: ResourceUsage,
        processesStarted: Int,
        hosts: [Host],
        masters: ResourceUsage? = nil,
        remotes: [Remote] = [],
        history: HistoryStore.Statistics? = nil
    ) {
        self.mode = mode
        self.openInterval = openInterval
        self.closedInterval = closedInterval
        self.lowPowerMode = lowPowerMode
        self.warmup = warmup
        self.window = window
        self.usage = usage
        self.processesStarted = processesStarted
        self.hosts = hosts
        self.masters = masters
        self.remotes = remotes
        self.history = history
    }

    /// CPU time as a share of one core over the window.
    public var ownPercent: Double { percent(usage.ownSeconds) }
    public var childPercent: Double { percent(usage.childSeconds) }
    public var totalPercent: Double { percent(usage.ownSeconds + usage.childSeconds) }
    public var interruptWakeupsPerSecond: Double { perSecond(usage.interruptWakeups) }
    public var idleWakeupsPerSecond: Double { perSecond(usage.idleWakeups) }

    public var text: String {
        let nameWidth = max(20, hosts.map { $0.name.count + 8 }.max() ?? 0)
        func pad(_ text: String) -> String {
            text.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
        }
        let state = switch mode {
        case .closed: "popover closed, rounds every \(Self.seconds(closedInterval))"
        case .open: "popover open, rounds every \(Self.seconds(openInterval))"
        case let .detail(host): "detail window of \(host) visible, rounds every \(Self.seconds(openInterval)) for it and \(Self.seconds(closedInterval)) for the others"
        }
        var lines = [
            "FleetBar bench: \(state) (Low Power Mode \(lowPowerMode ? "on" : "off")), \(hosts.count) host\(hosts.count == 1 ? "" : "s")",
            String(format: "warm-up %.1f s, then a window of %.1f s", warmup, window),
            "",
            pad("host") + "rounds  readings  failures",
        ]
        for host in hosts {
            let name = pad("\(host.name) (\(host.isLocal ? "local" : "ssh"))")
            var line = name + String(format: "%6d  %8d  %8d", host.rounds, host.readings, host.failures)
            if let path = host.path { line += "  " + path }
            lines.append(line)
        }
        lines += [
            "",
            String(format: "own CPU               %8.3f s  %7.3f%% of one core", usage.ownSeconds, ownPercent),
            String(format: "reaped children CPU   %8.3f s  %7.3f%%", usage.childSeconds, childPercent),
            String(format: "total                 %8.3f s  %7.3f%%", usage.ownSeconds + usage.childSeconds, totalPercent),
            "processes started     \(processesStarted)",
            String(format: "wake-ups              %.2f/s interrupt, %.2f/s package idle", interruptWakeupsPerSecond, idleWakeupsPerSecond),
        ]
        if usage.childInterruptWakeups > 0 {
            lines.append(String(format: "children's wake-ups   %.2f/s interrupt", perSecond(usage.childInterruptWakeups)))
        }
        if let masters {
            lines += [
                String(format: "ssh masters CPU       %8.3f s  %7.3f%%, %.2f/s interrupt wake-ups", masters.ownSeconds, percent(masters.ownSeconds), perSecond(masters.interruptWakeups)),
                String(format: "FleetBar and ssh      %8.3f s  %7.3f%%", usage.ownSeconds + usage.childSeconds + masters.ownSeconds, percent(usage.ownSeconds + usage.childSeconds + masters.ownSeconds)),
            ]
        }
        if let history {
            let perWrite = history.writes > 0 ? String(format: ", %.0f µs per write", history.cpuSeconds / Double(history.writes) * 1e6) : ""
            lines.append(String(format: "history written       %d writes, %d lines, %d bytes, %.3f ms CPU", history.writes, history.lines, history.bytes, history.cpuSeconds * 1000) + perWrite + " (a scratch folder)")
        }
        if !remotes.isEmpty {
            lines += ["", "remote CPU (the connection's sshd and everything under it)"]
            for remote in remotes {
                guard let seconds = remote.seconds else {
                    lines.append(pad(remote.name) + "   unread (needs ~/.local/bin/fleetbar-agent)")
                    continue
                }
                let perRound = remote.rounds > 0 ? String(format: ", %.1f ms per round", seconds / Double(remote.rounds) * 1000) : ""
                lines.append(pad(remote.name) + String(format: "%8.3f s  %7.3f%% of one core", seconds, percent(seconds)) + perRound)
            }
        }
        return lines.joined(separator: "\n")
    }

    private func percent(_ seconds: Double) -> Double {
        window > 0 ? seconds / window * 100 : 0
    }

    private func perSecond(_ count: UInt64) -> Double {
        window > 0 ? Double(count) / window : 0
    }

    /// "3 s", "2.5 s".
    private static func seconds(_ value: Double) -> String {
        value == value.rounded() ? "\(Int(value)) s" : String(format: "%.1f s", value)
    }
}
