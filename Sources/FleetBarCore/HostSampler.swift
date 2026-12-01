import Foundation
import MachineStatus
import os

/// What a host's loop is asked for in one round.
public struct RoundRequest: Sendable, Equatable {
    /// List the busiest processes for the card. Only the open popover,
    /// `--json` and `--bench open` show them, so other rounds leave them
    /// out.
    public var processes: Bool
    /// The host's detail window is on screen: run the extra probes (every
    /// process with its command line, the GPU).
    public var detail: Bool
    /// The fleet's snapshot for a server's agent (`fleet {…}`, see
    /// FleetLine), sent with the round so fleetbar on the server answers
    /// for every host; nil when nothing is shared with the server.
    public var fleet: String?
    /// Whether a server's recorder should run (the setting
    /// 「Mac が寝ている間もサーバーで記録する」); nil leaves it as it is
    /// (`--bench`, the tests).
    public var recorder: Bool?
    /// The start of the newest ten-minute bucket FleetBar has for the host:
    /// a server's recorder is asked for what it kept from then on, once a
    /// connection is made and every hour after. nil asks for nothing.
    public var historySince: Date?

    public init(processes: Bool, detail: Bool = false, fleet: String? = nil, recorder: Bool? = nil, historySince: Date? = nil) {
        self.processes = processes
        self.detail = detail
        self.fleet = fleet
        self.recorder = recorder
        self.historySince = historySince
    }
}

/// A server's recorder as FleetBar last saw it.
public struct RecorderState: Sendable, Equatable {
    public enum Service: Sendable, Equatable {
        case running
        /// Installed, but the service manager does not run it.
        case stopped
        /// Switched off: the service and its history are removed.
        case off
        /// A system without a service manager FleetBar knows.
        case unsupported
        case failed(String)
    }

    public var service: Service
    /// What the recorder said about itself when FleetBar last asked; nil
    /// when it did not answer.
    public var status: RecorderStatus?
    /// When FleetBar last heard from the recorder (its `status`).
    public var checked: Date?

    public init(service: Service, status: RecorderStatus? = nil, checked: Date? = nil) {
        self.service = service
        self.status = status
        self.checked = checked
    }

    /// As `fleetbar status` and `doctor` show it.
    public func snapshot(now: Date) -> FleetSnapshot.Agent.Recorder {
        switch service {
        case .running:
            if let status, let checked {
                FleetSnapshot.Agent.Recorder(running: status, checked: checked, now: now)
            } else {
                FleetSnapshot.Agent.Recorder(state: "running")
            }
        case .stopped: FleetSnapshot.Agent.Recorder(state: "stopped")
        case .off: FleetSnapshot.Agent.Recorder(state: "off")
        case .unsupported: FleetSnapshot.Agent.Recorder(state: "unsupported")
        case let .failed(reason): FleetSnapshot.Agent.Recorder(state: "failed", problem: reason)
        }
    }
}

/// One finished round as it leaves a host's loop.
public struct RoundReport: Sendable, Equatable {
    public var result: RoundResult
    public var started: Date
    /// Seconds the round took: for a server, the round trip of its ssh
    /// command.
    public var duration: Double
    /// Where the server's agent stood after the round; nil for This Mac.
    public var agentStatus: AgentStatus?
    /// fleetbar for the server's own agents, once checked.
    public var companions: AgentCompanions?
    /// The server's recorder, once checked.
    public var recorder: RecorderState?
    /// Buckets the server's recorder kept, fetched in this round.
    public var backfill: [HistoryBucket]?

    public init(
        result: RoundResult,
        started: Date,
        duration: Double,
        agentStatus: AgentStatus? = nil,
        companions: AgentCompanions? = nil,
        recorder: RecorderState? = nil,
        backfill: [HistoryBucket]? = nil
    ) {
        self.result = result
        self.started = started
        self.duration = duration
        self.agentStatus = agentStatus
        self.companions = companions
        self.recorder = recorder
        self.backfill = backfill
    }
}

/// One host's source of rounds. The host's loop owns it and calls it
/// serially; only the `Sendable` results leave that loop.
public protocol HostSampler: AnyObject {
    func sample(_ request: RoundRequest) async -> RoundResult
    /// Where a server's agent stands; nil for a sampler without one.
    var agentStatus: AgentStatus? { get }
    /// fleetbar for the server's own agents; nil until checked.
    var companions: AgentCompanions? { get }
    /// The server's recorder; nil until checked.
    var recorder: RecorderState? { get }
    /// Buckets a server's recorder kept, fetched since the last call.
    func takeBackfill() -> [HistoryBucket]?
    /// Ends whatever the sampler keeps running between rounds (an agent's
    /// stream), once the host's loop is over.
    func shutdown() async
}

public extension HostSampler {
    var agentStatus: AgentStatus? { nil }
    var companions: AgentCompanions? { nil }
    var recorder: RecorderState? { nil }
    func takeBackfill() -> [HistoryBucket]? { nil }
    func shutdown() async {}
}

/// A host read with Rayon's MachineStatus through a runner: every SSH
/// host. A round that asks for processes appends FleetBar's probe
/// (`RemoteProbe`) to the monitor script's command, so the process names
/// come from command lines and a detail window gets its extra figures
/// without another ssh process.
public final class RemoteHostSampler: HostSampler {
    /// Disk counters older than this are not differenced: the rate over a
    /// long gap says little about now.
    static let diskBaselineLimit = 30.0

    private let sampler = ServerStatusSampler()
    private let runner: ServerStatusSampler.Runner
    private var cores: Int?
    // What a connection reads once; nil until its first probe answers.
    private var coreLevels: [CoreLevel]?
    private var interface: PrimaryInterface??
    private var diskBaseline: (counters: DiskCounters, date: Date)?

    public init(runner: @escaping ServerStatusSampler.Runner) {
        self.runner = runner
    }

    public func sample(_ request: RoundRequest) async -> RoundResult {
        let mode: RemoteProbe.Mode? = request.detail ? .detail : (request.processes ? .card : nil)
        var once: RemoteProbe.Once = []
        if coreLevels == nil { once.insert(.levels) }
        if interface == nil { once.insert(.interface) }
        let probeOutput = OSAllocatedUnfairLock<String?>(initialState: nil)
        let base = runner
        let run: ServerStatusSampler.Runner = if let mode {
            { [once] command in
                // Only the monitor script carries the probe; MachineStatus's
                // GPU probe and the core count run as they are.
                guard command.contains("RAYON_KERNEL") else { return await base(command) }
                let (monitor, probe) = RemoteProbe.split(await base(command + " ; " + RemoteProbe.command(mode, once: once)))
                probeOutput.withLock { $0 = probe }
                return monitor
            }
        } else {
            base
        }
        var cores = cores
        var result = await sampleRound(sampler, cores: &cores, runner: run)
        self.cores = cores
        switch result {
        case .empty:
            // A new connection reads everything again.
            coreLevels = nil
            interface = nil
            diskBaseline = nil
        case var .reading(reading):
            if let mode, let probe = probeOutput.withLock({ $0 }) {
                RemoteProbe.apply(probe, to: &reading, mode: mode)
                applyExtras(RemoteProbe.sections(probe), to: &reading)
            } else {
                diskBaseline = nil
            }
            result = .reading(reading)
        case .baseline:
            break
        }
        return result
    }

    /// The probe's performance levels, interface and disk counters.
    private func applyExtras(_ sections: [String: String], to reading: inout HostReading) {
        if let levels = sections["levels"] {
            coreLevels = CoreLevels.parse(levels)
        } else if reading.kernel == "Linux" {
            coreLevels = []
        }
        if let line = sections["net"] {
            interface = .some(PrimaryInterface.parse(line))
        }
        reading.coreLevels = coreLevels ?? []
        reading.primaryInterface = interface ?? nil
        let counters = sections["disk"].flatMap { reading.kernel == "Linux" ? DiskStats.parseLinux($0) : DiskStats.parseIOReg($0) }
        if let counters {
            if let baseline = diskBaseline {
                let elapsed = reading.date.timeIntervalSince(baseline.date)
                if elapsed <= Self.diskBaselineLimit {
                    reading.diskIO = DiskIO.between(baseline.counters, counters, elapsed: elapsed)
                }
            }
            diskBaseline = (counters, reading.date)
        } else {
            diskBaseline = nil
        }
    }
}

public enum HostSamplers {
    /// This Mac reads its own kernel and starts no process; a server is read
    /// by its agent (`AgentHostSampler`), or by MachineStatus's monitor
    /// script over ssh while the agent cannot be used or `agents` is nil.
    /// `link` and `events` reach the agent's stream between rounds: the
    /// fleet line FleetBar sends after a refresh the server asked for, and
    /// the server's own requests.
    public static func make(for host: HostEntry, controlDirectory: URL?, agents: AgentBundle?, link: AgentLink? = nil, events: (@Sendable (AgentEvent) -> Void)? = nil) -> any HostSampler {
        guard !host.isLocal, let alias = host.ssh, let agents else {
            return make(for: host, controlDirectory: controlDirectory)
        }
        let fallback = RemoteHostSampler(runner: CommandRunner.runner(for: host, controlDirectory: controlDirectory))
        let controlPath = controlDirectory.flatMap(CommandRunner.controlPath(in:))
        return AgentHostSampler(remote: SSHAgentRemote(alias: alias, controlPath: controlPath), bundle: agents, fallback: fallback, link: link, events: events)
    }

    /// Without agents: This Mac and MachineStatus over ssh.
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
        await deliver(RoundReport(
            result: result,
            started: started,
            duration: seconds,
            agentStatus: sampler.agentStatus,
            companions: sampler.companions,
            recorder: sampler.recorder,
            backfill: sampler.takeBackfill()
        ))
    }
    await sampler.shutdown()
}
