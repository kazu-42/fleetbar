import FleetBarCore
import Foundation

/// `FleetBar --bench open|closed SECONDS`: the app's own model and host
/// loops without the UI, with the popover held open or closed. Once every
/// host has had a round past its baseline it measures SECONDS and prints
/// what this process and the children it reaped spent over that window,
/// from `proc_pid_rusage`. Drawing the popover is not part of it.
@MainActor
enum Bench {
    static let warmupLimit: Duration = .seconds(30)

    static func run(mode: CLICommand.BenchMode, seconds: Int) async -> Int32 {
        let store = HostStore()
        do {
            _ = try store.load()
        } catch {
            FileHandle.standardError.write(Data("FleetBar: \(store.url.path): \(describeHostsError(error))\n".utf8))
            return 1
        }
        let model = MonitorModel(store: store, defaults: appDefaults)
        let clock = ContinuousClock()
        let warmupStart = clock.now
        var detailHost: String?
        if case let .detail(host) = mode { detailHost = host }
        guard model.startHeadless(popoverOpen: mode == .open, detailHost: detailHost) else {
            FileHandle.standardError.write(Data("FleetBar: no host named \"\(detailHost ?? "")\" in \(store.url.path)\n".utf8))
            return 1
        }
        while !model.everyHostSampled, clock.now - warmupStart < warmupLimit {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let warmup = clock.now - warmupStart

        model.resetRoundCounts()
        let launchesBefore = ProcessRunner.launchCount
        guard let before = ResourceUsage.current() else { return unreadable() }
        let start = clock.now
        // Without a tolerance the system may stretch a long sleep by up to
        // a tenth, and the window with it.
        try? await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(50))
        await model.stopSampling()
        let window = clock.now - start
        guard let after = ResourceUsage.current() else { return unreadable() }

        func interval(open: Bool) -> Double {
            RefreshPolicy.interval(RefreshContext(
                popoverOpen: open,
                lowPowerMode: model.lowPowerMode,
                paused: false,
                openInterval: model.openInterval,
                closedInterval: model.closedInterval
            ))
        }
        let report = BenchReport(
            mode: mode,
            openInterval: interval(open: true),
            closedInterval: interval(open: false),
            lowPowerMode: model.lowPowerMode,
            warmup: warmup.seconds,
            window: window.seconds,
            usage: after.since(before),
            processesStarted: ProcessRunner.launchCount - launchesBefore,
            hosts: model.roundCounts.map { host, counts in
                BenchReport.Host(
                    name: host.name,
                    isLocal: host.isLocal,
                    rounds: counts.rounds,
                    readings: counts.readings,
                    failures: counts.failures
                )
            }
        )
        print(report.text)
        return 0
    }

    /// The app's settings, for its open and closed intervals. Read only:
    /// the bench changes no setting.
    private static var appDefaults: UserDefaults {
        let identifier = "local.fleetbar.FleetBar"
        if Bundle.main.bundleIdentifier == identifier { return .standard }
        return UserDefaults(suiteName: identifier) ?? .standard
    }

    private static func unreadable() -> Int32 {
        FileHandle.standardError.write(Data("FleetBar: proc_pid_rusage could not read this process\n".utf8))
        return 1
    }
}
