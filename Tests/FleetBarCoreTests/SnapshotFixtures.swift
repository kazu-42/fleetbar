@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation

/// Made-up hosts for the snapshot, pick and CLI tests: no real names,
/// addresses or processes.
enum SnapshotFixtures {
    static func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    static let now = date("2026-11-30T12:00:00Z")
    static let gib = 1_073_741_824.0

    static let mac = HostEntry.thisMac
    static let linux = HostEntry(name: "Build VM", ssh: "build-vm")
    static let studio = HostEntry(name: "Studio Mac", ssh: "studio-mac")
    static let down = HostEntry(name: "Old VM", ssh: "old-vm")

    /// This Mac: 12 cores, a busy afternoon.
    static func macReading(at date: Date = date("2026-11-30T11:59:55Z")) -> HostReading {
        var reading = HostReading(
            hostname: "example-mac.local",
            release: "macOS 27.0",
            kernel: "Darwin",
            uptimeSeconds: 86_400,
            cpuPercent: 31.25,
            cores: 12,
            load1: 4.5,
            load5: 3.75,
            load15: 3.0,
            memoryUsedBytes: 20 * gib,
            memoryTotalBytes: 36 * gib,
            swapUsedBytes: 0.5 * gib,
            swapTotalBytes: 2 * gib,
            disks: [DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 994e9, usedBytes: 612e9, freeBytes: 352e9)],
            receiveBytesPerSecond: 2_500_000,
            transmitBytesPerSecond: 600_000,
            topProcesses: [ProcessUsage(pid: 501, command: "swift-frontend", user: "you", cpuPercent: 96.04, residentBytes: 1.5 * gib)],
            date: date,
            cpuBreakdown: CPUBreakdown(user: 20.5, system: 10.75, nice: 0),
            memoryBreakdown: MemoryBreakdown(parts: [.init(kind: .app, bytes: 14 * gib), .init(kind: .free, bytes: 6 * gib)], pressure: .normal),
            processTable: ProcessTable(
                byCPU: [
                    ProcessUsage(pid: 501, command: "swift-frontend", user: "you", cpuPercent: 96.04, residentBytes: 1.5 * gib),
                    ProcessUsage(pid: 502, command: "Safari", user: "you", cpuPercent: 12.5, residentBytes: 2 * gib),
                ],
                byMemory: [],
                date: date,
                allUsers: false
            ),
            gpus: [GPUReading(name: "Apple M4 Pro", vendor: .apple, deviceUtilization: 18.04)]
        )
        reading.coreLevels = [CoreLevel(name: "Performance", logicalCores: 8), CoreLevel(name: "Efficiency", logicalCores: 4)]
        return reading
    }

    /// A Linux server: 16 cores, nearly idle, read by its agent.
    static func linuxReading(at date: Date = date("2026-11-30T11:59:50Z")) -> HostReading {
        HostReading(
            hostname: "build-vm",
            release: "Ubuntu 24.04 LTS",
            kernel: "Linux",
            uptimeSeconds: 1_000_000,
            cpuPercent: 2.5,
            cores: 16,
            load1: 0.5,
            load5: 0.25,
            load15: 0.125,
            memoryUsedBytes: 8 * gib,
            memoryTotalBytes: 64 * gib,
            swapUsedBytes: 0,
            swapTotalBytes: 0,
            disks: [
                DiskUsage(mountPoint: "/", sizeBytes: 200e9, usedBytes: 50e9, freeBytes: 140e9),
                DiskUsage(mountPoint: "/data", sizeBytes: 2000e9, usedBytes: 1000e9, freeBytes: 900e9),
            ],
            receiveBytesPerSecond: 12_000,
            transmitBytesPerSecond: 3_000,
            topProcesses: [],
            date: date,
            cpuBreakdown: CPUBreakdown(user: 1.5, system: 0.75, ioWait: 0.25, nice: 0),
            memoryBreakdown: MemoryBreakdown(parts: [.init(kind: .used, bytes: 8 * gib), .init(kind: .available, bytes: 54 * gib), .init(kind: .free, bytes: 20 * gib)])
        )
    }

    /// A Mac over SSH with its load past its cores: busy.
    static func studioReading(at date: Date = date("2026-11-30T11:59:58Z")) -> HostReading {
        HostReading(
            hostname: "studio-mac.local",
            release: "macOS 26.1",
            kernel: "Darwin",
            uptimeSeconds: 3_600,
            cpuPercent: 97,
            cores: 10,
            load1: 11,
            load5: 9.5,
            load15: 8,
            memoryUsedBytes: 30 * gib,
            memoryTotalBytes: 32 * gib,
            swapUsedBytes: 3 * gib,
            swapTotalBytes: 4 * gib,
            disks: [DiskUsage(mountPoint: "/System/Volumes/Data", sizeBytes: 494e9, usedBytes: 470e9, freeBytes: 20e9)],
            receiveBytesPerSecond: 0,
            transmitBytesPerSecond: 0,
            topProcesses: [],
            date: date,
            memoryBreakdown: MemoryBreakdown(parts: [.init(kind: .used, bytes: 30 * gib)], pressure: .warning)
        )
    }

    /// This Mac, on Wi-Fi since early morning, its latest round out.
    static func macHost(processes: Bool, maxAge: Double) -> FleetSnapshot.Host {
        var host = FleetSnapshot.Host(entry: mac, reading: macReading(), consecutiveFailures: 0, source: .native, now: now, maxAge: maxAge, processes: processes)
        host.connectivity = FleetSnapshot.Connectivity(path: "satisfied", interface: "wifi", changedAt: date("2026-11-30T08:12:30Z"), lastRound: "up")
        return host
    }

    static func snapshot(processes: Bool = false, maxAge: Double = FleetSnapshot.defaultMaxAge) -> FleetSnapshot {
        FleetSnapshot(
            generatedAt: now,
            appRunning: true,
            maxAgeSeconds: maxAge,
            hosts: [
                macHost(processes: processes, maxAge: maxAge),
                FleetSnapshot.Host(entry: linux, reading: linuxReading(), consecutiveFailures: 0, source: .agent, now: now, maxAge: maxAge, processes: processes),
                FleetSnapshot.Host(entry: studio, reading: studioReading(), consecutiveFailures: 0, source: .machinestatus, now: now, maxAge: maxAge, processes: processes),
                // Answered once, three hours ago, and not since.
                FleetSnapshot.Host(entry: down, reading: linuxReading(at: date("2026-11-30T09:00:00Z")), consecutiveFailures: 4, source: .machinestatus, now: now, maxAge: maxAge, processes: processes),
            ]
        )
    }
}
