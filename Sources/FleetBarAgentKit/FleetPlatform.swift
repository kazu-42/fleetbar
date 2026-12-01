// What the fleetbar CLI and its sockets need of the system, the same on a
// Mac and on Linux (Glibc or the Static Linux SDK's musl), with nothing
// beyond FoundationEssentials there: a lock, numbers as text without
// String(format:), the user's home and the calls whose names differ.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// A value behind a mutex, for state that a dispatch queue and other
/// threads share (OSAllocatedUnfairLock is Apple's only).
public final class Locked<Value>: @unchecked Sendable {
    private let mutex: UnsafeMutablePointer<pthread_mutex_t>
    private var value: Value

    public init(_ value: Value) {
        self.value = value
        mutex = .allocate(capacity: 1)
        mutex.initialize(to: pthread_mutex_t())
        pthread_mutex_init(mutex, nil)
    }

    deinit {
        pthread_mutex_destroy(mutex)
        mutex.deinitialize(count: 1)
        mutex.deallocate()
    }

    public func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return try body(&value)
    }
}

/// Numbers and sizes as the CLI prints them, in fixed formats rather than
/// a locale's, so they read the same on every host.
public enum FleetText {
    private static let scales: [Double] = [1, 10, 100, 1000, 10000, 100_000, 1_000_000]

    /// `value` with exactly `places` decimals, rounded half away from
    /// zero: 15.5 → "15.5", 0.25 with 2 → "0.25", 4.5 with 2 → "4.50".
    public static func fixed(_ value: Double, _ places: Int) -> String {
        guard value.isFinite else { return "0" }
        let places = min(max(places, 0), scales.count - 1)
        let scaled = (abs(value) * scales[places]).rounded(.toNearestOrAwayFromZero)
        guard scaled < 9e15 else { return String(Int64(value.rounded())) }
        let units = Int64(scaled)
        let divisor = Int64(scales[places])
        let sign = value < 0 && units > 0 ? "-" : ""
        guard places > 0 else { return sign + String(units) }
        let fraction = String(units % divisor)
        return sign + String(units / divisor) + "." + String(repeating: "0", count: places - fraction.count) + fraction
    }

    /// A number as short as it reads: 4 → "4", 0.5 → "0.5" (printf's %g
    /// for the values a command line takes).
    public static func compact(_ value: Double) -> String {
        if value.isFinite, value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    /// Bytes in powers of 1024: "512 B", "1.5 KiB", "10.2 GiB".
    public static func bytes(_ value: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var amount = max(0, value)
        var index = 0
        while amount >= 1024, index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        return index == 0 ? "\(Int(amount.rounded())) B" : "\(fixed(amount, 1)) \(units[index])"
    }

    /// Bytes with two or three digits, for columns: "512 KiB", "245 MiB",
    /// "1.2 GiB", "12 GiB".
    public static func shortBytes(_ value: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var amount = max(0, value)
        var index = 0
        while amount >= 1024, index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        if index == 0 || amount >= 9.95 {
            return "\(Int(amount.rounded())) \(units[index])"
        }
        return "\(fixed(amount, 1)) \(units[index])"
    }

    /// `text` padded with spaces on the right to `width` characters (cut
    /// to it when longer), as NSString's padding(toLength:) does.
    public static func padded(_ text: String, to width: Int) -> String {
        text.count >= width ? String(text.prefix(width)) : text + String(repeating: " ", count: width - text.count)
    }

    /// `text` without the spaces and tabs around it.
    public static func trimmed(_ text: some StringProtocol) -> String {
        let isBlank: (Character) -> Bool = { $0 == " " || $0 == "\t" }
        guard let start = text.firstIndex(where: { !isBlank($0) }), let end = text.lastIndex(where: { !isBlank($0) }) else { return "" }
        return String(text[start ... end])
    }

    /// `text` with control characters replaced, for a terminal: a host's
    /// name or a mount comes from elsewhere and may hold anything.
    public static func printable(_ text: String) -> String {
        String(text.unicodeScalars.map { $0.value < 0x20 || ($0.value >= 0x7F && $0.value < 0xA0) ? "?" : Character($0) })
    }
}

/// The system, under the same names everywhere.
public enum FleetSystem {
    /// The user's home from the password database, so a caller whose HOME
    /// points elsewhere (an agent's own runtime home) still finds the
    /// socket. A static Linux binary cannot ask a directory service (GCP's
    /// OS Login, LDAP) for a user who is not in /etc/passwd; there the
    /// agent's own place, ~/.local/bin/fleetbar-agent, gives the home, and
    /// HOME only after that.
    public static var home: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            let path = String(cString: directory)
            if !path.isEmpty { return path }
        }
        let installed = "/" + AgentProtocol.installPath
        if let executable = linkTarget("/proc/self/exe"), executable.hasSuffix(installed), executable.count > installed.count {
            return String(executable.dropLast(installed.count))
        }
        if let home = getenv("HOME") { return String(cString: home) }
        return "/"
    }

    /// The host's name, as `uname -n` prints it.
    public static var hostname: String {
        var name = utsname()
        guard uname(&name) == 0 else { return "localhost" }
        return withUnsafePointer(to: &name.nodename) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
        }
    }

    /// `uname -s` and `uname -m`.
    public static var machine: (kernel: String, arch: String) {
        var name = utsname()
        guard uname(&name) == 0 else { return ("unknown", "unknown") }
        func text<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
        }
        return (text(&name.sysname), text(&name.machine))
    }

    public static func isTerminal(_ descriptor: Int32) -> Bool {
        isatty(descriptor) == 1
    }

    public static var environment: [String: String] {
        ProcessInfo.processInfo.environment
    }

    /// `path`'s directory: "/a/b/c.sock" → "/a/b".
    public static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "." }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    /// This build runs on a Mac.
    public static var isDarwin: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// Whether `path` names a file this user may run.
    public static func isExecutable(_ path: String) -> Bool {
        access(path, X_OK) == 0
    }

    public static func sleep(seconds: Double) {
        guard seconds > 0 else { return }
        var request = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - Double(Int(seconds))) * 1e9))
        var remaining = timespec()
        while nanosleep(&request, &remaining) != 0, errno == EINTR {
            request = remaining
        }
    }

    /// A monotonic clock in seconds, for ages that must not follow the
    /// wall clock (or another host's).
    public static var uptime: Double {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    public static func errorText(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    /// A small text file's contents; nil when it cannot be read or is
    /// longer than `limit`.
    public static func readFile(_ path: String, limit: Int = 1 << 20) -> String? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw in
                #if canImport(Glibc)
                Glibc.read(descriptor, raw.baseAddress, raw.count)
                #elseif canImport(Musl)
                Musl.read(descriptor, raw.baseAddress, raw.count)
                #else
                Darwin.read(descriptor, raw.baseAddress, raw.count)
                #endif
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            bytes.append(contentsOf: chunk[0 ..< count])
            if bytes.count > limit { return nil }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Where a symbolic link points; nil when `path` is not one.
    public static func linkTarget(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count >= 0 else { return nil }
        return String(decoding: buffer[0 ..< count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
