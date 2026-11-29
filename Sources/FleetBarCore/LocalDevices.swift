import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

/// This Mac's devices that Stats shows besides CPU and memory: the disks'
/// counters, the battery and the interface to the network. Each call asks
/// IOKit or configd directly and starts no process; the sampler calls them
/// only in rounds of an open popover or detail window.
enum LocalDevices {
    /// The bytes read and written since boot, summed over every block
    /// storage driver (`IOBlockStorageDriver`'s `Statistics`), as Stats
    /// reads them.
    static func diskCounters() -> DiskCounters? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var read: UInt64 = 0
        var written: UInt64 = 0
        var found = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let statistics = property(entry, "Statistics") as? [String: Any],
                  let bytesRead = (statistics["Bytes (Read)"] as? NSNumber)?.uint64Value,
                  let bytesWritten = (statistics["Bytes (Write)"] as? NSNumber)?.uint64Value
            else {
                continue
            }
            read &+= bytesRead
            written &+= bytesWritten
            found = true
        }
        return found ? DiskCounters(read: read, written: written) : nil
    }

    /// The internal battery from IOPowerSources, with its health and cycle
    /// count from the `AppleSmartBattery` registry entry.
    static func battery() -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
            else {
                continue
            }
            return BatteryReading.reading(powerSource: description, smartBattery: smartBattery())
        }
        return nil
    }

    private static func smartBattery() -> [String: Any]? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        var properties: [String: Any] = [:]
        for key in ["IsCharging", "CycleCount", "DesignCapacity", "AppleRawMaxCapacity", "NominalChargeCapacity", "BatteryData"] {
            if let value = property(entry, key) {
                properties[key] = value
            }
        }
        return properties
    }

    /// The interface macOS routes IPv4 through (configd's
    /// `State:/Network/Global/IPv4`), whether it is up and running, and its
    /// IPv4 address.
    static func primaryInterface() -> PrimaryInterface? {
        guard let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let name = global["PrimaryInterface"] as? String
        else {
            return nil
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else {
            return PrimaryInterface(name: name, isUp: false)
        }
        defer { freeifaddrs(first) }
        var isUp = false
        var address: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) where String(cString: entry.pointee.ifa_name) == name {
            let flags = Int32(entry.pointee.ifa_flags)
            if flags & IFF_UP != 0, flags & IFF_RUNNING != 0 {
                isUp = true
            }
            guard address == nil, let socket = entry.pointee.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(socket, socklen_t(socket.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                address = host.withUnsafeBytes { bytes in
                    String(decoding: bytes.prefix(bytes.firstIndex(of: 0) ?? bytes.count), as: UTF8.self)
                }
            }
        }
        return PrimaryInterface(name: name, isUp: isUp, localAddress: address)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
