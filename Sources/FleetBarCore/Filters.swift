import Foundation
import MachineStatus

/// Which network interfaces count towards a host's traffic.
public enum NetworkFilter {
    /// Loopback, tunnels, bridges and virtual links. Traffic through a
    /// tunnel (Tailscale, a VPN) or a container bridge also crosses a
    /// physical interface, so counting both would show it twice. macOS:
    /// awdl/llw/nan (peer-to-peer Wi-Fi), anpi, ap (access point), gif,
    /// stf, utun, bridge, vmnet. Linux: veth, docker, br-, virbr and the
    /// usual overlay and VPN links.
    static let virtualPrefixes = [
        "lo", "utun", "tailscale", "awdl", "llw", "nan", "gif", "stf", "anpi", "ap", "bridge",
        "veth", "docker", "br-", "virbr", "vmnet", "vboxnet", "tun", "tap", "wg", "zt",
        "cni", "flannel", "cali", "vxlan", "kube-", "dummy",
    ]

    public static func isPhysical(_ device: String) -> Bool {
        !virtualPrefixes.contains { device.hasPrefix($0) }
    }

    /// Bytes per second summed over the physical interfaces; nil when the
    /// round had no network reading at all (a gap, not zero traffic).
    public static func totals(_ elements: [ServerStatus.NetworkInfo.NetworkInfoElement]) -> (receive: Int, transmit: Int)? {
        guard !elements.isEmpty else { return nil }
        let physical = elements.filter { isPhysical($0.device) }
        return (
            physical.reduce(0) { $0 + $1.rxBytesPerSec },
            physical.reduce(0) { $0 + $1.txBytesPerSec }
        )
    }
}

/// Which mounts are disks worth showing, main disk first.
public enum DiskFilter {
    /// Kernel and boot filesystems, snap images, container layers, and on
    /// macOS the runtime mounts (cryptexes of simulator runtimes, app
    /// translocation) and simulator volumes.
    static let hiddenPrefixes = [
        "/dev", "/run", "/sys", "/proc", "/snap", "/boot",
        "/var/lib/docker", "/var/lib/containers", "/var/lib/kubelet", "/var/snap",
        "/var/run", "/private/var/run", "/private/var/folders", "/Library/Developer/CoreSimulator",
    ]

    /// macOS's helper volumes in the system container. They share the
    /// container's space with the data volume.
    static let darwinSystemVolumes = [
        "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update",
        "/System/Volumes/xarts", "/System/Volumes/iSCPreboot", "/System/Volumes/Hardware",
    ]

    /// macOS keeps user data on this volume; `/` is the sealed, read-only
    /// system snapshot and would always look nearly full.
    static let darwinDataVolume = "/System/Volumes/Data"

    public static func disks(_ elements: [ServerStatus.FileSystemInfo.FileSystemInfoElement]) -> [DiskUsage] {
        let hasDataVolume = elements.contains { $0.mountPoint == darwinDataVolume }
        let shown = elements.filter { element in
            let mount = element.mountPoint
            if hasDataVolume, mount == "/" { return false }
            return !(hiddenPrefixes + darwinSystemVolumes).contains { isPath(mount, inside: $0) }
        }
        let main = hasDataVolume ? darwinDataVolume : "/"
        return shown
            .map(DiskUsage.init)
            .sorted { lhs, rhs in
                if (lhs.mountPoint == main) != (rhs.mountPoint == main) {
                    return lhs.mountPoint == main
                }
                if lhs.sizeBytes != rhs.sizeBytes {
                    return lhs.sizeBytes > rhs.sizeBytes
                }
                return lhs.mountPoint < rhs.mountPoint
            }
    }

    /// `/dev` covers `/dev` and `/dev/shm`, not `/devices`.
    static func isPath(_ path: String, inside directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}

/// One mounted filesystem. `size`, `used` and `free` are df's figures as
/// MachineStatus formats them ("98G", "1.8T": powers of 1024, rounded to
/// two or three digits); the byte values are parsed back from those.
public struct DiskUsage: Sendable, Equatable, Identifiable {
    public var mountPoint: String
    public var size: String
    public var used: String
    public var free: String
    /// df's capacity column: used / (used + available), 0-100.
    public var percent: Double

    public var id: String { mountPoint }
    public var sizeBytes: Double { Format.parseDfSize(size) ?? 0 }
    public var usedBytes: Double { Format.parseDfSize(used) ?? 0 }
    public var freeBytes: Double { Format.parseDfSize(free) ?? 0 }

    public init(mountPoint: String, size: String, used: String, free: String, percent: Double) {
        self.mountPoint = mountPoint
        self.size = size
        self.used = used
        self.free = free
        self.percent = percent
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
