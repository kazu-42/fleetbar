// The snapshot, the placement and the fleetbar CLI live in FleetBarAgentKit,
// which builds for the servers' agents too; FleetBarCore hands them on to
// the app and its tests and adds what only the Mac has: FleetBar's own
// readings and the app's socket.
@_exported import FleetBarAgentKit
import Foundation

extension FleetReading {
    /// FleetBar's reading of a host, as the snapshot takes it.
    public init(_ reading: HostReading, isLocal: Bool) {
        let available: Double = if let available = reading.memoryBreakdown?.bytes(.available), available >= 0 {
            min(available, reading.memoryTotalBytes)
        } else {
            // What macOS and MachineStatus count as used leaves out memory
            // the system gives back on demand.
            max(0, reading.memoryTotalBytes - reading.memoryUsedBytes)
        }
        let table = reading.processTable
        let rows = table?.byCPU ?? reading.topProcesses
        // Left out where the round read none (a closed popover's), so an
        // empty list means no process to list.
        let listed = table != nil || !reading.topProcesses.isEmpty
        let scope: FleetSnapshot.ProcessScope? = if let table {
            table.allUsers ? .all : .user
        } else if !rows.isEmpty {
            isLocal ? .user : .all
        } else {
            nil
        }
        self.init(
            kernel: reading.kernel,
            release: reading.release,
            date: reading.date,
            cpuPercent: reading.cpuPercent,
            cpuUser: reading.cpuBreakdown?.user,
            cpuSystem: reading.cpuBreakdown?.system,
            cpuIOWait: reading.cpuBreakdown?.ioWait,
            logicalCores: reading.cores,
            coreKinds: reading.coreLevels.map { FleetSnapshot.CoreKindCount(kind: $0.kind.rawValue, count: $0.logicalCores) },
            load1: reading.load1,
            load5: reading.load5,
            load15: reading.load15,
            memoryTotalBytes: reading.memoryTotalBytes,
            memoryUsedBytes: reading.memoryUsedBytes,
            memoryAvailableBytes: available,
            swapUsedBytes: reading.swapUsedBytes,
            swapTotalBytes: reading.swapTotalBytes,
            pressure: reading.memoryBreakdown?.pressure.map(Self.name),
            disks: reading.disks.map { FleetSnapshot.Disk(mount: $0.mountPoint, totalBytes: Snap.bytes($0.sizeBytes), freeBytes: Snap.bytes($0.freeBytes)) },
            receiveBytesPerSecond: reading.receiveBytesPerSecond,
            transmitBytesPerSecond: reading.transmitBytesPerSecond,
            gpuPercent: reading.gpus.compactMap(\.deviceUtilization).max(),
            processes: listed ? rows.map {
                FleetSnapshot.Process(pid: $0.pid, name: $0.command, user: $0.user, cpuPercent: $0.cpuPercent, rssBytes: $0.residentBytes.map(Snap.bytes))
            } : nil,
            processScope: scope
        )
    }

    static func name(_ pressure: MemoryPressure) -> String {
        switch pressure {
        case .normal: "normal"
        case .warning: "warning"
        case .critical: "critical"
        }
    }
}

extension FleetSnapshot.Host {
    /// One host's entry from FleetBar's latest reading of it (nil before
    /// the first), how many rounds in a row failed since, and how it was
    /// read. Process lists only with `processes`.
    public init(
        entry: HostEntry,
        reading: HostReading?,
        consecutiveFailures: Int,
        source: FleetSnapshot.Source,
        now: Date,
        maxAge: Double,
        processes: Bool
    ) {
        self.init(
            name: entry.name,
            ssh: entry.ssh,
            isLocal: entry.isLocal,
            reading: reading.map { FleetReading($0, isLocal: entry.isLocal) },
            consecutiveFailures: consecutiveFailures,
            source: source,
            now: now,
            maxAge: maxAge,
            processes: processes
        )
    }
}
