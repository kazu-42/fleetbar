import FleetBarAgentKit
import Foundation

// A host's agent and FleetBar's reading of it: FleetBar turns each round an
// agent sends into the reading it shows, and a Mac's agent turns This Mac's
// reading of itself into the round it sends. Both directions live here so
// the tests can carry a reading through the line and back.

extension HostReading {
    /// A round from a host's agent; `date` is when it arrived.
    public init(agent round: AgentRound, date: Date) {
        let rates = round.interfaces.map { InterfaceRate(device: $0.device, receive: $0.receive, transmit: $0.transmit) }
        let network = NetworkFilter.totals(rates: rates)
        let processes = round.processes
        let byCPU = (processes?.byCPU ?? []).map(ProcessUsage.init(agent:))
        func load(_ index: Int) -> Double {
            index < round.load.count ? Self.roundedLoad(round.load[index]) : 0
        }
        self.init(
            hostname: round.hostname,
            release: round.release,
            kernel: round.kernel,
            uptimeSeconds: round.uptime,
            cpuPercent: round.cpu ?? 0,
            cores: round.cores,
            load1: load(0),
            load5: load(1),
            load15: load(2),
            memoryUsedBytes: round.memory.used,
            memoryTotalBytes: round.memory.total,
            swapUsedBytes: round.memory.swapUsed,
            swapTotalBytes: round.memory.swapTotal,
            disks: DiskFilter.shown(round.disks.map {
                DiskUsage(mountPoint: $0.mount, sizeBytes: $0.size, usedBytes: $0.used, freeBytes: $0.free)
            }),
            receiveBytesPerSecond: network?.receive,
            transmitBytesPerSecond: network?.transmit,
            topProcesses: Array(byCPU.prefix(3)),
            date: date,
            cpuBreakdown: round.cpuParts.map { CPUBreakdown(user: $0.user, system: $0.system, ioWait: $0.ioWait, nice: $0.nice) },
            coreUsage: round.coreUse,
            memoryBreakdown: Self.memoryBreakdown(round.memory),
            interfaces: rates.map {
                InterfaceTraffic(device: $0.device, receive: $0.receive, transmit: $0.transmit, isPhysical: NetworkFilter.isPhysical($0.device))
            },
            processTable: processes.map {
                ProcessTable(
                    byCPU: Array(byCPU.prefix(ProcessTable.limit)),
                    byMemory: Array($0.byMemory.prefix(ProcessTable.limit)).map(ProcessUsage.init(agent:)),
                    date: date,
                    allUsers: $0.allUsers
                )
            },
            gpus: round.gpus.map(GPUReading.init(agent:))
        )
        coreLevels = round.levels.map { CoreLevel(name: $0.name, logicalCores: $0.cores) }
        diskIO = round.diskIO.map {
            DiskIO(readBytesPerSecond: $0.read, writeBytesPerSecond: $0.write, totalRead: $0.totalRead, totalWritten: $0.totalWritten)
        }
        battery = round.battery.map {
            BatteryReading(
                level: $0.level, onAC: $0.onAC, isCharging: $0.isCharging, isCharged: $0.isCharged,
                minutesRemaining: $0.minutesRemaining, health: $0.health, cycles: $0.cycles
            )
        }
        primaryInterface = round.primaryInterface.map { PrimaryInterface(name: $0.name, isUp: $0.isUp, localAddress: $0.address) }
        temperatures = round.sensors.map { TemperatureReading(chip: $0.chip, label: $0.label, celsius: $0.celsius) }
        processIO = round.processIO.map {
            ProcessIOUsage(pid: $0.pid, command: $0.name, readBytesPerSecond: $0.read, writeBytesPerSecond: $0.write)
        }
    }

    private static func memoryBreakdown(_ memory: AgentRound.Memory) -> MemoryBreakdown? {
        let parts = memory.parts.compactMap { part in
            MemoryBreakdown.Kind(agentName: part.kind).map { MemoryBreakdown.Part(kind: $0, bytes: part.bytes) }
        }
        guard !parts.isEmpty else { return nil }
        return MemoryBreakdown(parts: parts, pressure: memory.pressure.flatMap(MemoryPressure.init(rawValue:)))
    }
}

extension AgentRound {
    /// This Mac's reading of itself, as a Mac's agent sends it.
    public init(reading: HostReading) {
        let memory = AgentRound.Memory(
            used: reading.memoryUsedBytes,
            total: reading.memoryTotalBytes,
            swapUsed: reading.swapUsedBytes,
            swapTotal: reading.swapTotalBytes,
            parts: reading.memoryBreakdown?.parts.map { .init(kind: $0.kind.agentName, bytes: $0.bytes) } ?? [],
            pressure: reading.memoryBreakdown?.pressure?.rawValue
        )
        self.init(
            hostname: reading.hostname,
            release: reading.release,
            kernel: reading.kernel ?? "Darwin",
            uptime: reading.uptimeSeconds,
            cpu: reading.cpuPercent,
            cpuParts: reading.cpuBreakdown.map { .init(user: $0.user, system: $0.system, ioWait: $0.ioWait, nice: $0.nice) },
            cores: reading.cores,
            coreUse: reading.coreUsage,
            load: [reading.load1, reading.load5, reading.load15],
            memory: memory,
            disks: reading.disks.map { .init(mount: $0.mountPoint, size: $0.sizeBytes, used: $0.usedBytes, free: $0.freeBytes) },
            interfaces: reading.interfaces.map { .init(device: $0.device, receive: $0.receive, transmit: $0.transmit) },
            diskIO: reading.diskIO.map { .init(read: $0.readBytesPerSecond, write: $0.writeBytesPerSecond, totalRead: $0.totalRead, totalWritten: $0.totalWritten) },
            processes: reading.processTable.map { table in
                .init(byCPU: table.byCPU.map(AgentRound.Process.init(usage:)), byMemory: table.byMemory.map(AgentRound.Process.init(usage:)), allUsers: table.allUsers)
            },
            gpus: reading.gpus.map(AgentRound.GPU.init(reading:)),
            levels: reading.coreLevels.map { .init(name: $0.name, kind: $0.kind.rawValue, cores: $0.logicalCores) },
            primaryInterface: reading.primaryInterface.map { .init(name: $0.name, isUp: $0.isUp, address: $0.localAddress) },
            sensors: reading.temperatures.map { .init(chip: $0.chip, label: $0.label, celsius: $0.celsius) },
            processIO: reading.processIO.map { .init(pid: $0.pid, name: $0.command, read: $0.readBytesPerSecond, write: $0.writeBytesPerSecond) },
            battery: reading.battery.map {
                .init(level: $0.level, onAC: $0.onAC, isCharging: $0.isCharging, isCharged: $0.isCharged, minutesRemaining: $0.minutesRemaining, health: $0.health, cycles: $0.cycles)
            }
        )
    }
}

extension ProcessUsage {
    init(agent process: AgentRound.Process) {
        self.init(
            pid: process.pid,
            command: process.name,
            user: process.user,
            cpuPercent: process.cpu,
            residentBytes: process.resident,
            memoryPercent: process.memoryPercent,
            commandLine: process.args,
            elapsedSeconds: process.elapsed
        )
    }
}

extension AgentRound.Process {
    init(usage: ProcessUsage) {
        self.init(
            pid: usage.pid,
            name: usage.command,
            args: usage.commandLine,
            user: usage.user,
            cpu: usage.cpuPercent,
            resident: usage.residentBytes,
            memoryPercent: usage.memoryPercent,
            elapsed: usage.elapsedSeconds
        )
    }
}

extension GPUReading {
    init(agent gpu: AgentRound.GPU) {
        self.init(
            name: gpu.name,
            vendor: gpu.vendor == "nvidia" ? .nvidia : .apple,
            deviceUtilization: gpu.utilization,
            rendererUtilization: gpu.renderer,
            tilerUtilization: gpu.tiler,
            memoryUsedBytes: gpu.memoryUsed,
            memoryLimitBytes: gpu.memoryLimit,
            coreCount: gpu.cores
        )
    }
}

extension AgentRound.GPU {
    init(reading gpu: GPUReading) {
        self.init(
            name: gpu.name,
            vendor: gpu.vendor == .nvidia ? "nvidia" : "apple",
            utilization: gpu.deviceUtilization,
            renderer: gpu.rendererUtilization,
            tiler: gpu.tilerUtilization,
            memoryUsed: gpu.memoryUsedBytes,
            memoryLimit: gpu.memoryLimitBytes,
            cores: gpu.coreCount
        )
    }
}

extension MemoryBreakdown.Kind {
    /// The part's name on the agent's line.
    var agentName: String {
        switch self {
        case .used: "used"
        case .app: "app"
        case .wired: "wired"
        case .compressed: "compressed"
        case .tagStorage: "tagStorage"
        case .cached: "cached"
        case .buffers: "buffers"
        case .available: "available"
        case .free: "free"
        }
    }

    init?(agentName: String) {
        let kinds: [MemoryBreakdown.Kind] = [.used, .app, .wired, .compressed, .tagStorage, .cached, .buffers, .available, .free]
        guard let kind = kinds.first(where: { $0.agentName == agentName }) else { return nil }
        self = kind
    }
}

/// A Mac's agent: This Mac's own sampler, run on the Mac it is on. Its
/// rounds are what This Mac's column shows of itself, the user's own
/// processes in the popover and every user's (from `/bin/ps`, at most
/// every five seconds) in a detail window.
public final class LocalAgentSource: AgentRoundSource {
    private let sampler: LocalHostSampler

    public init(source: any LocalSource = LiveLocalSource()) {
        sampler = LocalHostSampler(source: source)
    }

    public func round(_ request: AgentRequest) async -> AgentRound? {
        let probes = request.probes
        switch await sampler.sample(RoundRequest(processes: probes.contains(.processes), detail: request.detail)) {
        case let .reading(reading):
            return AgentRound(reading: reading)
        case .baseline:
            return AgentRound(baseline: true, hostname: "", release: "", kernel: "Darwin", uptime: 0, memory: .init(used: 0, total: 0, swapUsed: 0, swapTotal: 0))
        case .empty:
            return nil
        }
    }
}
