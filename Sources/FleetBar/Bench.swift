import FleetBarCore
import Foundation

/// `FleetBar --bench open|closed SECONDS`: the app's own model and host
/// loops without the UI, with the popover held open or closed. Once every
/// host has had a round past its baseline it measures SECONDS and prints
/// what this process and the children it reaped spent over that window,
/// from `proc_pid_rusage`. Drawing the popover is not part of it.
///
/// The bench keeps ssh master connections of its own (in a directory of
/// its own under /tmp, whose short path a socket needs), so the running
/// app's rounds count neither here nor on the servers. Each server's cost
/// is read through that connection before and after the window with
/// `fleetbar-agent sshd-usage`: the CPU of the sshd process serving it and
/// of everything under it. The children still running at the start (an
/// agent's ssh) are subtracted, as their whole life is counted when they
/// are reaped at the end.
@MainActor
enum Bench {
    static let warmupLimit: Duration = .seconds(45)

    static func run(mode: CLICommand.BenchMode, seconds: Int, agents: Bool) async -> Int32 {
        let store = HostStore()
        let hosts: [HostEntry]
        do {
            hosts = try store.load()
        } catch {
            FileHandle.standardError.write(Data("FleetBar: \(store.url.path): \(describeHostsError(error))\n".utf8))
            return 1
        }
        let connections = BenchConnections()
        defer { connections.remove() }
        // The history as the app keeps it, in a folder of the bench's own:
        // the app's own history would count the bench's rounds twice.
        let history = HistoryStore(directory: connections.directory.appending(path: "history", directoryHint: .isDirectory))
        let model = MonitorModel(store: store, defaults: appDefaults, controlDirectory: .some(connections.directory), agents: agents, history: history)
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

        let servers = hosts.compactMap { host in host.ssh.map { (host: host, alias: $0) } }
        // The servers are read first and last, so their reads stay out of
        // FleetBar's own counters.
        var remoteBefore: [String: Double] = [:]
        var mastersBefore: [Int32: ResourceUsage] = [:]
        for server in servers {
            remoteBefore[server.host.name] = await connections.remoteSeconds(alias: server.alias)
            if let pid = await connections.masterPID(alias: server.alias), let usage = ResourceUsage.current(pid: pid) {
                mastersBefore[pid] = usage
            }
        }

        model.resetRoundCounts()
        history.flush()
        let historyBefore = history.statistics
        let launchesBefore = ProcessRunner.launchCount
        let liveBefore = ResourceUsage.liveChildren()
        guard let before = ResourceUsage.current() else { return unreadable() }
        let start = clock.now
        // Without a tolerance the system may stretch a long sleep by up to
        // a tenth, and the window with it.
        try? await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(50))
        let counts = model.roundCounts
        await model.stopSampling()
        let window = clock.now - start
        history.flush()
        guard let after = ResourceUsage.current() else { return unreadable() }
        var written = history.statistics
        written.writes -= historyBefore.writes
        written.lines -= historyBefore.lines
        written.bytes -= historyBefore.bytes
        written.cpuSeconds -= historyBefore.cpuSeconds
        let launches = ProcessRunner.launchCount - launchesBefore

        var masters: ResourceUsage?
        for (pid, earlier) in mastersBefore {
            guard let now = ResourceUsage.current(pid: pid) else { continue }
            let used = now.since(earlier)
            masters = masters.map { sum in
                var sum = sum
                sum.userSeconds += used.userSeconds
                sum.systemSeconds += used.systemSeconds
                sum.interruptWakeups += used.interruptWakeups
                sum.idleWakeups += used.idleWakeups
                return sum
            } ?? used
        }
        var remotes: [BenchReport.Remote] = []
        for server in servers {
            let rounds = counts.first { $0.host == server.host }?.counts.rounds ?? 0
            var seconds: Double?
            if let earlier = remoteBefore[server.host.name], let now = await connections.remoteSeconds(alias: server.alias) {
                seconds = now - earlier
            }
            remotes.append(.init(name: server.host.name, seconds: seconds, rounds: rounds))
        }

        func interval(open: Bool) -> Double {
            RefreshPolicy.interval(RefreshContext(
                popoverOpen: open,
                lowPowerMode: model.lowPowerMode,
                paused: false,
                openInterval: model.openInterval,
                closedInterval: model.closedInterval
            ))
        }
        var usage = after.since(before)
        usage.childUserSeconds -= liveBefore.userSeconds + liveBefore.childUserSeconds
        usage.childSystemSeconds -= liveBefore.systemSeconds + liveBefore.childSystemSeconds
        usage.childInterruptWakeups &-= liveBefore.interruptWakeups
        let report = BenchReport(
            mode: mode,
            openInterval: interval(open: true),
            closedInterval: interval(open: false),
            lowPowerMode: model.lowPowerMode,
            warmup: warmup.seconds,
            window: window.seconds,
            usage: usage,
            processesStarted: launches,
            hosts: counts.map { host, counts, status in
                BenchReport.Host(
                    name: host.name,
                    isLocal: host.isLocal,
                    rounds: counts.rounds,
                    readings: counts.readings,
                    failures: counts.failures,
                    path: status.map(\.benchLabel)
                )
            },
            masters: masters,
            remotes: remotes,
            history: written
        )
        print(report.text)
        for server in servers {
            await connections.closeMaster(alias: server.alias)
        }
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

/// The bench's own ssh master connections: a directory only this user can
/// enter, removed at the end with the masters closed.
struct BenchConnections {
    let directory: URL

    init() {
        directory = URL(fileURLWithPath: "/tmp/fleetbar-bench-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    private func arguments(_ alias: String) -> [String] {
        CommandRunner.sshArguments(alias: alias, controlPath: CommandRunner.controlPath(in: directory))
    }

    /// The server's CPU seconds for this connection so far, from its agent.
    func remoteSeconds(alias: String) async -> Double? {
        let result = await ProcessRunner.capture(
            "/usr/bin/ssh",
            arguments: arguments(alias) + [#"/bin/sh -c '"$HOME/.local/bin/fleetbar-agent" sshd-usage'"#],
            timeout: CommandRunner.timeout
        )
        guard result.status == 0, let data = result.output.data(using: .utf8),
              let usage = try? JSONDecoder().decode(SSHDUsage.self, from: data)
        else {
            return nil
        }
        return usage.cpu + usage.live
    }

    private struct SSHDUsage: Decodable {
        var cpu: Double
        var live: Double
    }

    /// The pid of this connection's local master, from `ssh -O check`.
    func masterPID(alias: String) async -> Int32? {
        let result = await ProcessRunner.capture("/usr/bin/ssh", arguments: ["-O", "check"] + arguments(alias), timeout: 5)
        let text = result.errorOutput + result.output
        guard let range = text.range(of: "pid="), let end = text[range.upperBound...].firstIndex(of: ")") else { return nil }
        return Int32(text[range.upperBound ..< end])
    }

    func closeMaster(alias: String) async {
        _ = await ProcessRunner.capture("/usr/bin/ssh", arguments: ["-O", "exit"] + arguments(alias), timeout: 5)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
