import Foundation

/// The bytes a host's disks have read and written since it booted.
public struct DiskCounters: Sendable, Equatable {
    public var read: UInt64
    public var written: UInt64

    public init(read: UInt64, written: UInt64) {
        self.read = read
        self.written = written
    }
}

/// A host's disk activity: the rates since the round before and the totals
/// since boot, summed over its disks.
public struct DiskIO: Sendable, Equatable {
    public var readBytesPerSecond: Double
    public var writeBytesPerSecond: Double
    public var totalRead: Double
    public var totalWritten: Double

    public init(readBytesPerSecond: Double, writeBytesPerSecond: Double, totalRead: Double, totalWritten: Double) {
        self.readBytesPerSecond = readBytesPerSecond
        self.writeBytesPerSecond = writeBytesPerSecond
        self.totalRead = totalRead
        self.totalWritten = totalWritten
    }

    /// The rates between two readings `elapsed` seconds apart; nil without
    /// time between them. A total that went back (a disk was ejected or the
    /// host rebooted) counts as no activity rather than a negative rate.
    public static func between(_ earlier: DiskCounters, _ later: DiskCounters, elapsed: Double) -> DiskIO? {
        guard elapsed > 0, elapsed.isFinite else { return nil }
        let read = later.read >= earlier.read ? Double(later.read - earlier.read) : 0
        let written = later.written >= earlier.written ? Double(later.written - earlier.written) : 0
        return DiskIO(
            readBytesPerSecond: read / elapsed,
            writeBytesPerSecond: written / elapsed,
            totalRead: Double(later.read),
            totalWritten: Double(later.written)
        )
    }
}

/// Reads the disk counters a server prints.
public enum DiskStats {
    /// Linux's `/proc/diskstats`: fields 6 and 10 are the sectors read and
    /// written, always of 512 bytes. Only whole disks count; partitions,
    /// device-mapper and md volumes would count the same bytes again, and
    /// loop, RAM and optical devices are not disks.
    public static func parseLinux(_ text: String) -> DiskCounters? {
        var read: UInt64 = 0
        var written: UInt64 = 0
        var found = false
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 10, isWholeDisk(String(fields[2])),
                  let sectorsRead = UInt64(fields[5]), let sectorsWritten = UInt64(fields[9])
            else {
                continue
            }
            read += sectorsRead * 512
            written += sectorsWritten * 512
            found = true
        }
        return found ? DiskCounters(read: read, written: written) : nil
    }

    /// Whether a /proc/diskstats name is a whole disk: sda, vdb, xvda, hdc,
    /// nvme0n1 and mmcblk0, but not sda1, nvme0n1p2, mmcblk0p1, loop0,
    /// dm-0, md127, sr0 or zram0.
    static func isWholeDisk(_ name: String) -> Bool {
        if name.hasPrefix("nvme") {
            // nvme<controller>n<namespace>, partitions add p<n>.
            return name.dropFirst(4).allSatisfy { $0.isNumber || $0 == "n" } && name.contains("n")
        }
        if name.hasPrefix("mmcblk") {
            return name.dropFirst(6).allSatisfy(\.isNumber) && name.count > 6
        }
        for prefix in ["sd", "vd", "xvd", "hd"] where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count)
            return !rest.isEmpty && rest.allSatisfy(\.isLetter)
        }
        return false
    }

    /// A Mac's `ioreg -r -c IOBlockStorageDriver -w 0 -d 1`, or just its
    /// `"Statistics" = {…}` lines: the bytes read and written summed over
    /// every block storage driver (internal and external disks, and disk
    /// images while mounted).
    public static func parseIOReg(_ text: String) -> DiskCounters? {
        var read: UInt64 = 0
        var written: UInt64 = 0
        var found = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: " |\t"))
            guard line.hasPrefix("\"Statistics\" = {") else { continue }
            let numbers = AppleGPU.numbers(in: line)
            guard let bytesRead = numbers["Bytes (Read)"], let bytesWritten = numbers["Bytes (Write)"],
                  bytesRead >= 0, bytesWritten >= 0
            else {
                continue
            }
            read += UInt64(bytesRead)
            written += UInt64(bytesWritten)
            found = true
        }
        return found ? DiskCounters(read: read, written: written) : nil
    }
}
