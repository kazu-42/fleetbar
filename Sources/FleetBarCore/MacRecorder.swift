import Darwin
import FleetBarAgentKit
import Foundation

/// A Mac server's recorder reading (`fleetbar-agent record` on a Mac): the
/// counters This Mac's rounds read, except the interfaces' bytes, which it
/// reads 64 bits wide (`if_data64`): the 32-bit `if_data` the rounds use
/// wraps every 4 GiB, more than once in ten minutes on a busy link.
public enum MacRecorder {
    public static func sample(_ source: LiveLocalSource, now: Date = Date()) -> RecorderSample {
        let memory = source.memory()
        let system = source.system()
        return RecorderSample(
            date: now,
            bootTime: bootTime(),
            cpu: source.cpuTicks().map {
                RecorderCPUTicks(user: UInt64($0.user), nice: UInt64($0.nice), system: UInt64($0.system), idle: UInt64($0.idle), bits: 32)
            },
            interfaces: interfaceCounters(),
            disk: source.diskCounters().map { RecorderCounter(inbound: $0.read, outbound: $0.written) },
            load: [system.load1, system.load5, system.load15],
            memoryUsed: memory.map { Double($0.usedBytes) },
            memoryTotal: memory.map { Double($0.totalBytes) },
            swapUsed: memory.map { Double($0.swapUsedBytes) }
        )
    }

    /// `kern.boottime`, in whole seconds.
    static func bootTime() -> Int64? {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return nil }
        return Int64(boot.tv_sec)
    }

    /// Bytes in and out of each physical interface, from the routing
    /// socket's `RTM_IFINFO2` messages.
    static func interfaceCounters() -> [String: RecorderCounter] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return [:] }
        // Room for an interface that appears between the two calls.
        length += 4_096
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return [:] }
        var counters: [String: RecorderCounter] = [:]
        var offset = 0
        buffer.withUnsafeBytes { bytes in
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let size = Int(header.ifm_msglen)
                guard size > 0 else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let message = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                    if if_indextoname(UInt32(message.ifm_index), &name) != nil {
                        let device = String(cString: name)
                        if FleetFilters.isPhysical(device) {
                            counters[device] = RecorderCounter(inbound: message.ifm_data.ifi_ibytes, outbound: message.ifm_data.ifi_obytes)
                        }
                    }
                }
                offset += size
            }
        }
        return counters
    }
}
