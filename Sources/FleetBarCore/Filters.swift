import FleetBarAgentKit
import Foundation
import MachineStatus

/// Which network interfaces count towards a host's traffic.
public enum NetworkFilter {
    public static func isPhysical(_ device: String) -> Bool {
        FleetFilters.isPhysical(device)
    }

    /// Bytes per second summed over the physical interfaces; nil when the
    /// round had no network reading at all (a gap, not zero traffic).
    public static func totals(rates: [InterfaceRate]) -> (receive: Int, transmit: Int)? {
        guard !rates.isEmpty else { return nil }
        let physical = rates.filter { isPhysical($0.device) }
        return (
            physical.reduce(0) { $0 + $1.receive },
            physical.reduce(0) { $0 + $1.transmit }
        )
    }

    /// The same for one round of MachineStatus.
    public static func totals(_ elements: [ServerStatus.NetworkInfo.NetworkInfoElement]) -> (receive: Int, transmit: Int)? {
        totals(rates: elements.map { InterfaceRate(device: $0.device, receive: $0.rxBytesPerSec, transmit: $0.txBytesPerSec) })
    }
}

/// Which mounts are disks worth showing, main disk first (the lists are
/// `FleetFilters`', shared with fleetbar on a server).
public enum DiskFilter {
    /// The disks of one round of MachineStatus (df) worth showing.
    public static func disks(_ elements: [ServerStatus.FileSystemInfo.FileSystemInfoElement]) -> [DiskUsage] {
        shown(elements.map(DiskUsage.init))
    }

    /// The disks among `disks` worth showing, main disk first, then the
    /// largest.
    public static func shown(_ disks: [DiskUsage]) -> [DiskUsage] {
        FleetFilters.shownDisks(disks.map { ($0.mountPoint, $0.sizeBytes) }).map { disks[$0] }
    }
}

/// One mounted filesystem. The figures read like df's ("98G", "1.8T":
/// powers of 1024, two or three digits). This Mac's come from statfs and
/// its byte values are exact; a remote host's are df's figures as
/// MachineStatus formats them, and the byte values are parsed back from
/// those.
public struct DiskUsage: Sendable, Equatable, Identifiable {
    public var mountPoint: String
    public var size: String
    public var used: String
    public var free: String
    public var sizeBytes: Double
    public var usedBytes: Double
    /// Available to a user without root, as df's Available column.
    public var freeBytes: Double
    /// df's capacity column: used / (used + available), 0-100.
    public var percent: Double

    public var id: String { mountPoint }

    /// From df's figures.
    public init(mountPoint: String, size: String, used: String, free: String, percent: Double) {
        self.mountPoint = mountPoint
        self.size = size
        self.used = used
        self.free = free
        self.percent = percent
        sizeBytes = Format.parseDfSize(size) ?? 0
        usedBytes = Format.parseDfSize(used) ?? 0
        freeBytes = Format.parseDfSize(free) ?? 0
    }

    /// From byte counts, with the capacity rounded up to a whole percent
    /// as POSIX df rounds it.
    public init(mountPoint: String, sizeBytes: Double, usedBytes: Double, freeBytes: Double) {
        self.mountPoint = mountPoint
        self.sizeBytes = sizeBytes
        self.usedBytes = usedBytes
        self.freeBytes = freeBytes
        size = Format.dfSize(sizeBytes)
        used = Format.dfSize(usedBytes)
        free = Format.dfSize(freeBytes)
        let writable = usedBytes + freeBytes
        percent = writable > 0 ? min(100, (usedBytes / writable * 100).rounded(.up)) : 0
    }

    init(_ element: ServerStatus.FileSystemInfo.FileSystemInfoElement) {
        self.init(
            mountPoint: element.mountPoint,
            size: element.size,
            used: element.used,
            free: element.free,
            percent: Double(element.percent)
        )
    }
}
