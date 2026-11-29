#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// The server the agent runs on, through plain system calls. It compiles on
/// a Mac too, where /proc does not exist; only the Linux agent uses it.
public final class POSIXLinuxSystem: LinuxSystem {
    /// /proc and /sys files are small; anything longer is cut here.
    static let readLimit = 1 << 20
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)

    public init() {}

    public func read(_ path: String) -> String? {
        readBytes(path, limit: Self.readLimit).map { String(decoding: $0, as: UTF8.self) }
    }

    public func readBytes(_ path: String, limit: Int) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        while bytes.count < limit {
            let wanted = min(buffer.count, limit - bytes.count)
            let count = buffer.withUnsafeMutableBytes { Glue.read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return bytes.isEmpty ? nil : bytes
            }
            if count == 0 { break }
            bytes.append(contentsOf: buffer[0 ..< count])
        }
        return bytes
    }

    /// One read into the reusable buffer: /proc's small files arrive whole
    /// in it.
    public func withContents<Result>(_ path: String, _ body: (UnsafeRawBufferPointer) -> Result?) -> Result? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var count = 0
        while count < buffer.count {
            let read = buffer.withUnsafeMutableBytes { Glue.read(descriptor, $0.baseAddress! + count, $0.count - count) }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { break }
            count += read
        }
        guard count < buffer.count else {
            // Larger than the buffer: not one of the small files.
            return readBytes(path, limit: Self.readLimit).flatMap { $0.withUnsafeBytes(body) }
        }
        return buffer.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[0 ..< count])) }
    }

    public func list(_ directory: String) -> [String] {
        guard let stream = opendir(directory) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    public func space(_ path: String) -> (size: UInt64, used: UInt64, available: UInt64, device: UInt64)? {
        var info = statvfs()
        var status = stat()
        guard statvfs(path, &info) == 0, stat(path, &status) == 0 else { return nil }
        let unit = UInt64(info.f_frsize > 0 ? UInt64(info.f_frsize) : UInt64(info.f_bsize))
        let blocks = UInt64(info.f_blocks)
        let free = UInt64(info.f_bfree)
        return (
            size: blocks * unit,
            used: (blocks >= free ? blocks - free : 0) * unit,
            available: UInt64(info.f_bavail) * unit,
            device: UInt64(truncatingIfNeeded: status.st_dev)
        )
    }

    public func interfaceState(_ name: String) -> (address: String?, isUp: Bool)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found = false
        var isUp = false
        var address: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name) == name else { continue }
            found = true
            // IFF_UP is 0x1 on Linux and BSD alike.
            if UInt32(entry.pointee.ifa_flags) & 0x1 != 0 { isUp = true }
            guard address == nil, let socket = entry.pointee.ifa_addr, socket.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { inet in
                var raw = inet.pointee.sin_addr
                _ = inet_ntop(AF_INET, &raw, &text, socklen_t(text.count))
            }
            address = text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
        return found ? (address, isUp) : nil
    }

    public func nvidiaQuery() -> String? {
        #if os(Linux)
        let tool = "/usr/bin/nvidia-smi"
        guard access("/proc/driver/nvidia/version", R_OK) == 0, access(tool, X_OK) == 0 else { return nil }
        return Glue.run(tool, ["--query-gpu=name,utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits"], timeout: 5)
        #else
        return nil
        #endif
    }

    public var userID: UInt32 { UInt32(getuid()) }

    public var userName: String? {
        for key in ["USER", "LOGNAME"] {
            if let value = getenv(key).map({ String(cString: $0) }), !value.isEmpty, value.count <= 64,
               value.allSatisfy({ $0.isASCII && !$0.isWhitespace && ($0.asciiValue ?? 0) >= 0x20 }) {
                return value
            }
        }
        return nil
    }

    public var clockTicksPerSecond: Double {
        let ticks = sysconf(Int32(_SC_CLK_TCK))
        return ticks > 0 ? Double(ticks) : 100
    }

    public var pageSize: Double {
        let size = sysconf(Int32(_SC_PAGESIZE))
        return size > 0 ? Double(size) : 4096
    }

    public func monotonic() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    public func sleep(seconds: Double) {
        var request = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - Double(Int(seconds))) * 1e9))
        var remaining = timespec()
        while nanosleep(&request, &remaining) != 0, errno == EINTR {
            request = remaining
        }
    }
}

/// The C calls whose Swift names a method of the same name would hide.
enum Glue {
    static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        #if canImport(Glibc)
        Glibc.read(descriptor, buffer, count)
        #elseif canImport(Musl)
        Musl.read(descriptor, buffer, count)
        #else
        Darwin.read(descriptor, buffer, count)
        #endif
    }

    #if os(Linux)
    /// Runs a fixed program with fixed arguments and returns its output, or
    /// nil when it fails or takes longer than `timeout` seconds.
    static func run(_ path: String, _ arguments: [String], timeout: Double) -> String? {
        var pipeEnds: [Int32] = [0, 0]
        guard pipe(&pipeEnds) == 0 else { return nil }
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
        posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 1)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let environment: [UnsafeMutablePointer<CChar>?] = [strdup("LC_ALL=C"), strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            argv.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, path, &actions, nil, argv, environment)
        close(pipeEnds[1])
        defer { close(pipeEnds[0]) }
        guard spawned == 0 else { return nil }

        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = monotonicNow() + timeout
        var timedOut = false
        while output.count < 1 << 16 {
            let left = deadline - monotonicNow()
            guard left > 0 else {
                timedOut = true
                break
            }
            var poller = pollfd(fd: pipeEnds[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(left * 1000))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else {
                timedOut = true
                break
            }
            let count = chunk.withUnsafeMutableBytes { read(pipeEnds[0], $0.baseAddress, $0.count) }
            if count <= 0 { break }
            output.append(contentsOf: chunk[0 ..< count])
        }
        if timedOut { kill(child, SIGKILL) }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0, errno == EINTR {}
        guard !timedOut, status == 0 else { return nil }
        return String(decoding: output, as: UTF8.self)
    }

    private static func monotonicNow() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
    #endif
}
