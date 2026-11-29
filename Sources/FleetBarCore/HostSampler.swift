import Foundation
import MachineStatus
import os

/// What a host's loop is asked for in one round.
public struct RoundRequest: Sendable, Equatable {
    /// List the busiest processes. Only the open popover, an open detail
    /// window, `--json` and `--bench open` show them, so closed rounds
    /// leave them out.
    public var processes: Bool
    /// The host's detail window is on screen: run the extra probes (every
    /// process with its command line, the GPU).
    public var detail: Bool

    public init(processes: Bool, detail: Bool = false) {
        self.processes = processes || detail
        self.detail = detail
    }
}

/// One finished round as it leaves a host's loop.
public struct RoundReport: Sendable, Equatable {
    public var result: RoundResult
    public var started: Date
    /// Seconds the round took: for a server, the round trip of its ssh
    /// command.
    public var duration: Double

    public init(result: RoundResult, started: Date, duration: Double) {
        self.result = result
        self.started = started
        self.duration = duration
    }
}

/// One host's source of rounds. The host's loop owns it and calls it
/// serially; only the `Sendable` results leave that loop.
public protocol HostSampler: AnyObject {
    func sample(_ request: RoundRequest) async -> RoundResult
}

/// A host read with Rayon's MachineStatus through a runner: every SSH
/// host. A round that asks for processes appends FleetBar's probe
/// (`RemoteProbe`) to the monitor script's command, so the process names
/// come from command lines and a detail window gets its extra figures
/// without another ssh process.
public final class RemoteHostSampler: HostSampler {
    private let sampler = ServerStatusSampler()
    private let runner: ServerStatusSampler.Runner
    private var cores: Int?

    public init(runner: @escaping ServerStatusSampler.Runner) {
        self.runner = runner
    }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        let mode: RemoteProbe.Mode? = request.detail ? .detail : (request.processes ? .card : nil)
        let probeOutput = OSAllocatedUnfairLock<String?>(initialState: nil)
        let base = runner
        let run: ServerStatusSampler.Runner = if let mode {
            { command in
                // Only the monitor script carries the probe; MachineStatus's
                // GPU probe and the core count run as they are.
                guard command.contains("RAYON_KERNEL") else { return await base(command) }
                let (monitor, probe) = RemoteProbe.split(await base(command + " ; " + RemoteProbe.command(mode)))
                probeOutput.withLock { $0 = probe }
                return monitor
            }
        } else {
            base
        }
        var cores = cores
        var result = await sampleRound(sampler, cores: &cores, runner: run)
        self.cores = cores
        if case var .reading(reading) = result, let mode, let probe = probeOutput.withLock({ $0 }) {
            RemoteProbe.apply(probe, to: &reading, mode: mode)
            result = .reading(reading)
        }
        return result
    }
}

public enum HostSamplers {
    /// This Mac reads its own kernel and starts no process; every other
    /// host runs MachineStatus's monitor script over ssh.
    public static func make(for host: HostEntry, controlDirectory: URL?) -> any HostSampler {
        make(for: host) { CommandRunner.runner(for: $0, controlDirectory: controlDirectory) }
    }

    /// `runner` gives the remote hosts their runner; it is never asked for
    /// this Mac.
    public static func make(for host: HostEntry, runner: (HostEntry) -> ServerStatusSampler.Runner) -> any HostSampler {
        host.isLocal ? LocalHostSampler() : RemoteHostSampler(runner: runner(host))
    }
}

/// The loop that owns one host's sampler. It runs a round each time
/// `triggers` yields and hands the report to `deliver`, until the stream
/// ends or the task is cancelled. The sampler is made inside the loop and
/// never leaves it.
public func runHostLoop(
    sampler makeSampler: @escaping @Sendable () -> any HostSampler,
    triggers: AsyncStream<RoundRequest>,
    deliver: @escaping @Sendable (RoundReport) async -> Void
) async {
    let sampler = makeSampler()
    let clock = ContinuousClock()
    for await request in triggers {
        let started = Date()
        let start = clock.now
        let result = await sampler.sample(request)
        if Task.isCancelled { break }
        let elapsed = clock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        await deliver(RoundReport(result: result, started: started, duration: seconds))
    }
}
