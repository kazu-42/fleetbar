import Foundation
import MachineStatus

/// What a host's loop is asked for in one round.
public struct RoundRequest: Sendable, Equatable {
    /// List the busiest processes. Only the open popover, `--json` and
    /// `--bench open` show them, so closed rounds leave them out.
    public var processes: Bool

    public init(processes: Bool) {
        self.processes = processes
    }
}

/// One host's source of rounds. The host's loop owns it and calls it
/// serially; only the `Sendable` results leave that loop.
public protocol HostSampler: AnyObject {
    func sample(_ request: RoundRequest) async -> RoundResult
}

/// A host read with Rayon's MachineStatus through a runner: every SSH
/// host. Its monitor script always lists the processes, so the request
/// changes nothing.
public final class RemoteHostSampler: HostSampler {
    private let sampler = ServerStatusSampler()
    private let runner: ServerStatusSampler.Runner
    private var cores: Int?

    public init(runner: @escaping ServerStatusSampler.Runner) {
        self.runner = runner
    }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        var cores = cores
        let result = await sampleRound(sampler, cores: &cores, runner: runner)
        self.cores = cores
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
/// `triggers` yields and hands the result to `deliver`, until the stream
/// ends or the task is cancelled. The sampler is made inside the loop and
/// never leaves it.
public func runHostLoop(
    sampler makeSampler: @escaping @Sendable () -> any HostSampler,
    triggers: AsyncStream<RoundRequest>,
    deliver: @escaping @Sendable (RoundResult) async -> Void
) async {
    let sampler = makeSampler()
    for await request in triggers {
        let result = await sampler.sample(request)
        if Task.isCancelled { break }
        await deliver(result)
    }
}
