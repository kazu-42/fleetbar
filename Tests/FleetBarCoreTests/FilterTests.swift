import FleetBarCore
import MachineStatus
import Testing

@Suite struct NetworkFilterTests {
    @Test(arguments: ["en0", "en5", "eth0", "ens4", "enp0s3", "eno1", "wlan0", "wlp2s0"])
    func physicalInterfacesCount(device: String) {
        #expect(NetworkFilter.isPhysical(device))
    }

    @Test(arguments: [
        "lo", "lo0", "utun0", "utun12", "tailscale0", "awdl0", "llw0", "nan0", "gif0", "stf0", "anpi1", "ap1",
        "bridge0", "veth1a2b3c", "docker0", "br-0123abcd", "virbr0", "vmnet8", "tun0", "wg0",
    ])
    func virtualInterfacesAreLeftOut(device: String) {
        #expect(!NetworkFilter.isPhysical(device))
    }

    @Test func totalsSumOnlyPhysicalInterfaces() throws {
        let elements: [ServerStatus.NetworkInfo.NetworkInfoElement] = [
            .init(device: "en0", rxBytesPerSec: 1_000, txBytesPerSec: 100),
            .init(device: "en1", rxBytesPerSec: 500, txBytesPerSec: 50),
            .init(device: "utun3", rxBytesPerSec: 900, txBytesPerSec: 90),
            .init(device: "tailscale0", rxBytesPerSec: 900, txBytesPerSec: 90),
            .init(device: "lo0", rxBytesPerSec: 7_000, txBytesPerSec: 7_000),
        ]
        let totals = try #require(NetworkFilter.totals(elements))
        #expect(totals.receive == 1_500)
        #expect(totals.transmit == 150)
    }

    @Test func noInterfacesIsAGapNotZero() {
        #expect(NetworkFilter.totals([]) == nil)
    }
}

@Suite struct DiskFilterTests {
    private func mount(_ path: String, _ size: String, percent: Float = 10) -> ServerStatus.FileSystemInfo.FileSystemInfoElement {
        .init(mountPoint: path, size: size, used: "1G", free: "1G", percent: percent)
    }

    @Test func macOSShowsTheDataVolumeInsteadOfTheSealedRoot() {
        let disks = DiskFilter.disks([
            mount("/", "926G", percent: 3),
            mount("/dev", "387K", percent: 100),
            mount("/System/Volumes/VM", "926G"),
            mount("/System/Volumes/Preboot", "926G"),
            mount("/System/Volumes/Update", "926G"),
            mount("/System/Volumes/Update/mnt1", "926G"),
            mount("/System/Volumes/xarts", "550M"),
            mount("/System/Volumes/iSCPreboot", "550M"),
            mount("/System/Volumes/Hardware", "550M"),
            mount("/System/Volumes/Data", "926G", percent: 93),
            mount("/private/var/run/com.apple.security.cryptexd/mnt/iOS_1", "18G", percent: 98),
            mount("/Library/Developer/CoreSimulator/Volumes/iOS_1", "18G", percent: 98),
            mount("/Volumes/Backup", "1.8T", percent: 40),
        ])
        #expect(disks.map(\.mountPoint) == ["/System/Volumes/Data", "/Volumes/Backup"])
        #expect(disks.first?.percent == 93)
    }

    @Test func linuxShowsRootFirstThenTheLargestDisks() {
        let disks = DiskFilter.disks([
            mount("/", "97G"),
            mount("/boot/efi", "105M"),
            mount("/dev/shm", "7.8G"),
            mount("/run", "1.6G"),
            mount("/run/user/1000", "1.6G"),
            mount("/snap/core22/1380", "74M", percent: 100),
            mount("/sys/fs/cgroup", "7.8G"),
            mount("/proc/fs", "1G"),
            mount("/var/lib/docker/overlay2/abc/merged", "97G"),
            mount("/home", "200G"),
            mount("/data", "1.8T"),
        ])
        #expect(disks.map(\.mountPoint) == ["/", "/data", "/home"])
    }

    @Test func hiddenPrefixesMatchWholePathComponents() {
        let disks = DiskFilter.disks([mount("/", "10G"), mount("/devices", "5G"), mount("/runner", "4G"), mount("/bootcamp", "3G")])
        #expect(disks.map(\.mountPoint) == ["/", "/devices", "/runner", "/bootcamp"])
    }

    @Test func bytesAreParsedBackFromDfFigures() throws {
        let disk = try #require(DiskFilter.disks([.init(mountPoint: "/", size: "98G", used: "41G", free: "52G", percent: 44)]).first)
        #expect(disk.sizeBytes == 98 * 1_073_741_824)
        #expect(disk.usedBytes == 41 * 1_073_741_824)
        #expect(disk.freeBytes == 52 * 1_073_741_824)
        #expect(disk.percent == 44)
    }
}
