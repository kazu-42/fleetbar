// Which interfaces and mounts count, the same for FleetBar's views on the
// Mac (its NetworkFilter and DiskFilter use these lists) and for fleetbar's
// own reading of a server, so a host reads the same whoever reads it.

public enum FleetFilters {
    /// Loopback, tunnels, bridges and virtual links. Traffic through a
    /// tunnel (Tailscale, a VPN) or a container bridge also crosses a
    /// physical interface, so counting both would show it twice. macOS:
    /// awdl/llw/nan (peer-to-peer Wi-Fi), anpi, ap (access point), gif,
    /// stf, utun, bridge, vmnet. Linux: veth, docker, br-, virbr and the
    /// usual overlay and VPN links.
    public static let virtualInterfacePrefixes = [
        "lo", "utun", "tailscale", "awdl", "llw", "nan", "gif", "stf", "anpi", "ap", "bridge",
        "veth", "docker", "br-", "virbr", "vmnet", "vboxnet", "tun", "tap", "wg", "zt",
        "cni", "flannel", "cali", "vxlan", "kube-", "dummy",
    ]

    public static func isPhysical(_ device: String) -> Bool {
        !virtualInterfacePrefixes.contains { device.hasPrefix($0) }
    }

    /// Kernel and boot filesystems, snap images, container layers, and on
    /// macOS the runtime mounts (cryptexes of simulator runtimes, app
    /// translocation) and simulator volumes.
    public static let hiddenMountPrefixes = [
        "/dev", "/run", "/sys", "/proc", "/snap", "/boot",
        "/var/lib/docker", "/var/lib/containers", "/var/lib/kubelet", "/var/snap",
        "/var/run", "/private/var/run", "/private/var/folders", "/Library/Developer/CoreSimulator",
    ]

    /// macOS's helper volumes in the system container. They share the
    /// container's space with the data volume.
    public static let darwinSystemVolumes = [
        "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update",
        "/System/Volumes/xarts", "/System/Volumes/iSCPreboot", "/System/Volumes/Hardware",
    ]

    /// macOS keeps user data on this volume; `/` is the sealed, read-only
    /// system snapshot and would always look nearly full.
    public static let darwinDataVolume = "/System/Volumes/Data"

    /// The indices of the mounts worth showing among `mounts` (with their
    /// sizes), main disk first, then the largest.
    public static func shownDisks(_ mounts: [(mount: String, size: Double)]) -> [Int] {
        let hasDataVolume = mounts.contains { $0.mount == darwinDataVolume }
        let shown = mounts.indices.filter { index in
            let mount = mounts[index].mount
            if hasDataVolume, mount == "/" { return false }
            return !(hiddenMountPrefixes + darwinSystemVolumes).contains { isPath(mount, inside: $0) }
        }
        let main = hasDataVolume ? darwinDataVolume : "/"
        return shown.sorted { lhs, rhs in
            let left = mounts[lhs], right = mounts[rhs]
            if (left.mount == main) != (right.mount == main) {
                return left.mount == main
            }
            if left.size != right.size {
                return left.size > right.size
            }
            return left.mount < right.mount
        }
    }

    /// `/dev` covers `/dev` and `/dev/shm`, not `/devices`.
    public static func isPath(_ path: String, inside directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}
