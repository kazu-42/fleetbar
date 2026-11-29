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

        public init(name: String, isLocal: Bool, rounds: Int, readings: Int, failures: Int) {
            self.name = name
            self.isLocal = isLocal
            self.rounds = rounds
            self.readings = readings
            self.failures = failures
        }
    }

    public var popoverOpen: Bool
    /// Seconds between a healthy host's rounds in that state.
    public var interval: Double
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

    public init(
        popoverOpen: Bool,
        interval: Double,
        lowPowerMode: Bool,
        warmup: Double,
        window: Double,
        usage: ResourceUsage,
        processesStarted: Int,
        hosts: [Host]
    ) {
        self.popoverOpen = popoverOpen
        self.interval = interval
        self.lowPowerMode = lowPowerMode
        self.warmup = warmup
        self.window = window
        self.usage = usage
        self.processesStarted = processesStarted
        self.hosts = hosts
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
        var lines = [
            "FleetBar bench: popover \(popoverOpen ? "open" : "closed"), rounds every \(Self.seconds(interval))"
                + " (Low Power Mode \(lowPowerMode ? "on" : "off")), \(hosts.count) host\(hosts.count == 1 ? "" : "s")",
            String(format: "warm-up %.1f s, then a window of %.1f s", warmup, window),
            "",
            pad("host") + "rounds  readings  failures",
        ]
        for host in hosts {
            let name = pad("\(host.name) (\(host.isLocal ? "local" : "ssh"))")
            lines.append(name + String(format: "%6d  %8d  %8d", host.rounds, host.readings, host.failures))
        }
        lines += [
            "",
            String(format: "own CPU               %8.3f s  %7.3f%% of one core", usage.ownSeconds, ownPercent),
            String(format: "reaped children CPU   %8.3f s  %7.3f%%", usage.childSeconds, childPercent),
            String(format: "total                 %8.3f s  %7.3f%%", usage.ownSeconds + usage.childSeconds, totalPercent),
            "processes started     \(processesStarted)",
            String(format: "wake-ups              %.2f/s interrupt, %.2f/s package idle", interruptWakeupsPerSecond, idleWakeupsPerSecond),
        ]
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
