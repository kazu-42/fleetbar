#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Dispatch
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

// A snapshot socket: a Unix domain socket only its user can reach (a 0700
// directory, a 0600 socket, and the peer's uid checked on every
// connection). A client writes one line of JSON, a request, and reads one
// line of JSON, the answer or an error, and the server closes the
// connection. On the Mac the app answers with the snapshot it holds; on a
// server the agent's stream answers with what the Mac last sent it. A
// request returns what is already held and starts no sampling; only
// `refresh` asks for a round now, at most once every few seconds per host.
// While nobody connects the socket costs nothing: its listener is a
// dispatch source that fires only for a connection.

/// One request to a snapshot socket.
public struct SnapshotRequest: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The snapshot the app holds.
        case snapshot
        /// A round now for the hosts whose reading is older than `maxAge`
        /// (or lacks processes when they are asked for), then the snapshot.
        case refresh
    }

    public var request: Kind
    /// The client's schema version; the app answers only its own.
    public var schemaVersion: Int
    /// Names (or ssh destinations) of the hosts to report; nil for all.
    public var hosts: [String]?
    /// Include process lists.
    public var processes: Bool?
    /// Seconds after which a host's reading is stale.
    public var maxAge: Double?
    /// `refresh`: the longest the app waits for its rounds, in seconds.
    public var timeout: Double?

    /// The longest request line.
    public static let maximumLength = 4096
    public static let maximumTimeout: Double = 30
    /// The app's default wait for a refresh's rounds: a server's ssh
    /// command times out after 10 s.
    public static let defaultTimeout: Double = 12

    public init(request: Kind, hosts: [String]? = nil, processes: Bool? = nil, maxAge: Double? = nil, timeout: Double? = nil) {
        self.request = request
        schemaVersion = FleetSnapshot.schemaVersion
        self.hosts = hosts
        self.processes = processes
        self.maxAge = maxAge
        self.timeout = timeout
    }

    /// Reads and checks one request line (without its newline).
    public static func parse(_ data: Data) throws(SnapshotRequestError) -> SnapshotRequest {
        guard data.count <= maximumLength else { throw .tooLong }
        let request: SnapshotRequest
        do {
            request = try JSONDecoder().decode(SnapshotRequest.self, from: data)
        } catch {
            throw .malformed
        }
        guard request.schemaVersion == FleetSnapshot.schemaVersion else { throw .unsupportedVersion(request.schemaVersion) }
        if let hosts = request.hosts {
            guard hosts.count <= 64, hosts.allSatisfy({ !$0.isEmpty && $0.count <= 256 }) else { throw .badHosts }
        }
        if let maxAge = request.maxAge {
            guard maxAge.isFinite, maxAge >= 0, maxAge <= 86_400 else { throw .badMaxAge }
        }
        if let timeout = request.timeout {
            guard timeout.isFinite, timeout > 0, timeout <= maximumTimeout else { throw .badTimeout }
        }
        return request
    }

    public var line: Data {
        ((try? JSONEncoder().encode(self)) ?? Data()) + Data("\n".utf8)
    }
}

public enum SnapshotRequestError: Error, Equatable, Sendable {
    case tooLong
    case malformed
    case unsupportedVersion(Int)
    case badHosts
    case badMaxAge
    case badTimeout

    public var message: String {
        switch self {
        case .tooLong: "request longer than \(SnapshotRequest.maximumLength) bytes"
        case .malformed: "request is not a snapshot request in JSON"
        case let .unsupportedVersion(version): "schemaVersion \(version) is not supported; this FleetBar speaks \(FleetSnapshot.schemaVersion)"
        case .badHosts: "hosts must be at most 64 non-empty names"
        case .badMaxAge: "maxAge must be from 0 to 86400 seconds"
        case .badTimeout: "timeout must be above 0 and at most \(Int(SnapshotRequest.maximumTimeout)) seconds"
        }
    }
}

/// The answer when there is no snapshot to give.
public struct SnapshotFailure: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var error: String

    public init(error: String) {
        schemaVersion = FleetSnapshot.schemaVersion
        self.error = error
    }

    public var line: Data {
        ((try? FleetSnapshot.encoder(pretty: false).encode(self)) ?? Data(#"{"error":"internal"}"#.utf8)) + Data("\n".utf8)
    }
}

/// The socket calls, under the same names on a Mac and on Linux.
public enum SnapshotSocket {
    /// sun_path's size less its terminating NUL: 103 bytes on a Mac, 107
    /// on Linux.
    public static let maximumPathLength = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    #if canImport(Glibc)
    static let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    static let streamType = SOCK_STREAM
    #endif

    public static func address(_ path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumPathLength else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    public static func makeSocket() -> Int32 {
        socket(AF_UNIX, streamType, 0)
    }

    public static func connect(_ descriptor: Int32, to address: sockaddr_un) -> Int32 {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Glibc)
                Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #elseif canImport(Musl)
                Musl.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
    }

    public static func setTimeout(_ descriptor: Int32, _ seconds: Double) {
        var time = timeval()
        time.tv_sec = .init(Int(seconds))
        time.tv_usec = .init((seconds - Double(Int(seconds))) * 1_000_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    /// A write to a peer that went away fails instead of raising SIGPIPE
    /// (on Linux each write asks for that itself).
    public static func noSignalOnClosedPeer(_ descriptor: Int32) {
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    public static func read(_ descriptor: Int32, into buffer: inout [UInt8]) -> Int {
        buffer.withUnsafeMutableBytes { raw in
            #if canImport(Glibc)
            Glibc.read(descriptor, raw.baseAddress, raw.count)
            #elseif canImport(Musl)
            Musl.read(descriptor, raw.baseAddress, raw.count)
            #else
            Darwin.read(descriptor, raw.baseAddress, raw.count)
            #endif
        }
    }

    /// Writes all of `data`; false when the peer is gone or too slow.
    public static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                #if canImport(Darwin)
                let written = Darwin.write(descriptor, base + offset, raw.count - offset)
                #else
                let written = send(descriptor, base + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// The uid of the process at the other end of a connection.
    public static func peerUID(_ descriptor: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(descriptor, &uid, &gid) == 0 ? uid : nil
        #else
        // struct ucred: pid, uid, gid. SO_PEERCRED is 17 on every Linux.
        var credentials: (Int32, UInt32, UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout<(Int32, UInt32, UInt32)>.size)
        guard getsockopt(descriptor, SOL_SOCKET, 17, &credentials, &length) == 0 else { return nil }
        return uid_t(credentials.1)
        #endif
    }

    static func isSocket(_ mode: some BinaryInteger) -> Bool {
        UInt32(truncatingIfNeeded: mode) & UInt32(truncatingIfNeeded: S_IFMT) == UInt32(truncatingIfNeeded: S_IFSOCK)
    }

    static func setNonBlocking(_ descriptor: Int32, _ nonBlocking: Bool) {
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, nonBlocking ? flags | O_NONBLOCK : flags & ~O_NONBLOCK)
    }

    static func closeOnExec(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }
}

public enum SnapshotServerError: Error, Equatable, Sendable {
    /// Another server answers on the socket.
    case inUse
    /// The path is taken by something that is not a socket, or the
    /// directory belongs to another user.
    case pathTaken(String)
    case pathTooLong
    case system(String, Int32)
}

/// The server's end of a snapshot socket. `handler` answers each request
/// with the response line (a snapshot or a `SnapshotFailure`, without the
/// newline).
public final class SnapshotServer: @unchecked Sendable {
    public typealias Handler = @Sendable (SnapshotRequest) async -> Data

    /// A connection that sends no request in this many seconds is closed.
    static let readTimeout: Double = 2
    /// A response that cannot be written in this many seconds is dropped.
    static let writeTimeout: Double = 5
    /// More connections than this at once are closed at once.
    static let maximumConnections = 16

    public let path: String
    private let handler: Handler
    private let log: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "local.fleetbar.snapshot", qos: .utility)
    private let state = Locked(State())

    private struct State {
        var listener: Int32 = -1
        var source: (any DispatchSourceRead)?
        var connections: [Int32: Connection] = [:]
        /// The socket file's device and inode, to tell it from another's.
        var file: (dev: UInt64, ino: UInt64)?
    }

    public init(path: String, log: (@Sendable (String) -> Void)? = nil, handler: @escaping Handler) {
        self.path = path
        self.log = log
        self.handler = handler
    }

    /// Binds the socket and starts listening. A stale socket (nobody
    /// listening) is replaced; one that answers is taken over only with
    /// `takeOver` (a server agent's newest stream wins: an older one may
    /// be left from a connection that died while the Mac slept).
    public func start(takeOver: Bool = false) throws(SnapshotServerError) {
        guard let address = SnapshotSocket.address(path) else { throw .pathTooLong }
        try Self.prepareDirectory(FleetSystem.directory(of: path))
        var status = stat()
        if lstat(path, &status) == 0 {
            guard SnapshotSocket.isSocket(status.st_mode) else { throw .pathTaken(path) }
            if !takeOver, Self.answers(address) { throw .inUse }
            unlink(path)
        }
        let listener = SnapshotSocket.makeSocket()
        guard listener >= 0 else { throw .system("socket", errno) }
        // No umask around bind: it is the whole process's, and another
        // thread creating a file meanwhile would get it too. The directory
        // is 0700, so nobody else reaches the socket before its chmod.
        var bound = address
        let result = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = errno
            close(listener)
            throw .system("bind", error)
        }
        guard chmod(path, 0o600) == 0, listen(listener, 16) == 0 else {
            let error = errno
            close(listener)
            unlink(path)
            throw .system("listen", error)
        }
        var created = stat()
        let file = lstat(path, &created) == 0 ? (UInt64(truncatingIfNeeded: created.st_dev), UInt64(truncatingIfNeeded: created.st_ino)) : nil
        SnapshotSocket.setNonBlocking(listener, true)
        SnapshotSocket.closeOnExec(listener)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(listener) }
        state.withLock { state in
            state.listener = listener
            state.source = source
            state.file = file
        }
        source.resume()
        log?("Serving snapshots on \(path)")
    }

    public var isRunning: Bool {
        state.withLock { $0.source != nil }
    }

    /// Whether the socket file at `path` is still this server's: another
    /// server may have taken the path over, or someone removed it.
    public var ownsPath: Bool {
        guard let file = state.withLock({ $0.file }) else { return false }
        var status = stat()
        guard lstat(path, &status) == 0 else { return false }
        return UInt64(truncatingIfNeeded: status.st_dev) == file.dev && UInt64(truncatingIfNeeded: status.st_ino) == file.ino
    }

    /// Stops listening, and removes the socket file if it is still this
    /// server's.
    public func stop() {
        let owned = ownsPath
        let (source, connections) = state.withLock { state in
            defer {
                state.source = nil
                state.listener = -1
                state.connections = [:]
                state.file = nil
            }
            return (state.source, Array(state.connections.values))
        }
        guard let source else { return }
        source.cancel()
        connections.forEach { $0.finishOnQueue() }
        if owned { unlink(path) }
    }

    /// The directory is the user's own and only theirs; its parents are
    /// made as needed, 0700 too.
    static func prepareDirectory(_ directory: String) throws(SnapshotServerError) {
        var status = stat()
        if stat(directory, &status) != 0 {
            let parent = FleetSystem.directory(of: directory)
            if parent != directory, parent != "/", parent != "." {
                var parentStatus = stat()
                if stat(parent, &parentStatus) != 0 { try prepareDirectory(parent) }
            }
            if mkdir(directory, 0o700) != 0, errno != EEXIST { throw .system("mkdir", errno) }
            guard stat(directory, &status) == 0 else { throw .system("stat", errno) }
        }
        guard status.st_uid == getuid() else { throw .pathTaken(directory) }
        if UInt32(truncatingIfNeeded: status.st_mode) & 0o777 != 0o700, chmod(directory, 0o700) != 0 {
            throw .system("chmod", errno)
        }
    }

    /// Whether a server listens at `address`.
    static func answers(_ address: sockaddr_un) -> Bool {
        let probe = SnapshotSocket.makeSocket()
        guard probe >= 0 else { return false }
        defer { close(probe) }
        return SnapshotSocket.connect(probe, to: address) == 0
    }

    private func acceptPending() {
        let listener = state.withLock { $0.listener }
        guard listener >= 0 else { return }
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            guard let uid = SnapshotSocket.peerUID(client), uid == getuid() else {
                log?("Refused a connection from another user")
                close(client)
                continue
            }
            SnapshotSocket.closeOnExec(client)
            SnapshotSocket.setNonBlocking(client, true)
            SnapshotSocket.noSignalOnClosedPeer(client)
            let connection = Connection(descriptor: client, queue: queue, handler: handler) { [weak self] in
                self?.state.withLock { _ = $0.connections.removeValue(forKey: client) }
            }
            let admitted = state.withLock { state -> Bool in
                guard state.connections.count < Self.maximumConnections else { return false }
                state.connections[client] = connection
                return true
            }
            guard admitted else {
                close(client)
                continue
            }
            connection.start()
        }
    }

    /// One client: its request line, then the response, then close. The
    /// descriptor belongs to its read source: the response is written and
    /// the descriptor closed in the source's cancel handler, once dispatch
    /// has let go of it. Everything runs on the server's queue.
    private final class Connection: @unchecked Sendable {
        private let descriptor: Int32
        private let queue: DispatchQueue
        private let handler: Handler
        private let done: () -> Void
        private var buffer = Data()
        private var source: (any DispatchSourceRead)?
        private var timer: (any DispatchSourceTimer)?
        private var suspended = false
        private var response: Data?
        private var finished = false

        init(descriptor: Int32, queue: DispatchQueue, handler: @escaping Handler, done: @escaping () -> Void) {
            self.descriptor = descriptor
            self.queue = queue
            self.handler = handler
            self.done = done
        }

        func start() {
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            let descriptor = descriptor
            source.setEventHandler { [self] in readAvailable() }
            source.setCancelHandler { [self] in
                if let response {
                    // Blocking, with a time limit, so a large snapshot goes
                    // out whole.
                    SnapshotSocket.setNonBlocking(descriptor, false)
                    SnapshotSocket.setTimeout(descriptor, SnapshotServer.writeTimeout)
                    _ = SnapshotSocket.writeAll(descriptor, response)
                }
                close(descriptor)
                done()
            }
            self.source = source
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + SnapshotServer.readTimeout, leeway: .milliseconds(200))
            timer.setEventHandler { [self] in respond(SnapshotFailure(error: "no request within \(Int(SnapshotServer.readTimeout)) s").line) }
            self.timer = timer
            source.resume()
            timer.resume()
        }

        private func readAvailable() {
            guard !finished, !suspended else { return }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = SnapshotSocket.read(descriptor, into: &chunk)
            if count < 0, errno == EAGAIN || errno == EINTR { return }
            guard count > 0 else {
                // The client went away before a whole line.
                return finish()
            }
            buffer.append(contentsOf: chunk[0 ..< count])
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                handle(Data(buffer[buffer.startIndex ..< newline]))
            } else if buffer.count > SnapshotRequest.maximumLength {
                respond(SnapshotFailure(error: SnapshotRequestError.tooLong.message).line)
            }
        }

        private func handle(_ line: Data) {
            let request: SnapshotRequest
            do {
                request = try SnapshotRequest.parse(line)
            } catch {
                return respond(SnapshotFailure(error: error.message).line)
            }
            // Nothing more is read while the answer is made.
            timer?.cancel()
            timer = nil
            source?.suspend()
            suspended = true
            let handler = handler
            Task {
                let response = await handler(request)
                self.queue.async { self.respond(response + Data("\n".utf8)) }
            }
        }

        /// Hands the line to the cancel handler, which writes it and closes.
        private func respond(_ line: Data) {
            guard !finished else { return }
            response = line
            finish()
        }

        /// Closes, after the response if there is one. On the queue.
        func finish() {
            guard !finished else { return }
            finished = true
            timer?.cancel()
            timer = nil
            guard let source else { return }
            // A suspended source must run again to be cancelled.
            if suspended {
                suspended = false
                source.resume()
            }
            source.cancel()
        }

        /// `finish` from another thread.
        func finishOnQueue() {
            queue.async { self.finish() }
        }
    }
}

public enum SnapshotClientError: Error, Equatable, Sendable {
    /// Nothing listens on the socket: the app (or the stream) is not
    /// running.
    case notRunning
    /// No answer in time.
    case timedOut
    case failed(String)
}

/// The CLI's end of a snapshot socket.
public enum SnapshotClient {
    /// Sends `request` and returns the response line, within `timeout`
    /// seconds.
    public static func send(_ request: SnapshotRequest, to path: String, timeout: Double) -> Swift.Result<Data, SnapshotClientError> {
        guard let address = SnapshotSocket.address(path) else { return .failure(.notRunning) }
        let descriptor = SnapshotSocket.makeSocket()
        guard descriptor >= 0 else { return .failure(.failed("socket: \(FleetSystem.errorText(errno))")) }
        defer { close(descriptor) }
        SnapshotSocket.noSignalOnClosedPeer(descriptor)
        SnapshotSocket.setTimeout(descriptor, timeout)
        guard SnapshotSocket.connect(descriptor, to: address) == 0 else {
            return errno == ENOENT || errno == ECONNREFUSED ? .failure(.notRunning) : .failure(.failed("connect: \(FleetSystem.errorText(errno))"))
        }
        guard SnapshotSocket.writeAll(descriptor, request.line) else {
            return .failure(errno == EAGAIN ? .timedOut : .failed("write: \(FleetSystem.errorText(errno))"))
        }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = SnapshotSocket.read(descriptor, into: &chunk)
            if count < 0 {
                if errno == EINTR { continue }
                return .failure(errno == EAGAIN ? .timedOut : .failed("read: \(FleetSystem.errorText(errno))"))
            }
            if count == 0 { break }
            response.append(contentsOf: chunk[0 ..< count])
            if response.last == UInt8(ascii: "\n") { break }
            if response.count > 64 << 20 { return .failure(.failed("response too large")) }
        }
        guard let newline = response.firstIndex(of: UInt8(ascii: "\n")) else {
            return response.isEmpty ? .failure(.failed("the server closed the connection without an answer")) : .success(response)
        }
        return .success(response[response.startIndex ..< newline])
    }
}
