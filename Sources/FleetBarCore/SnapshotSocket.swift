import Darwin
import Foundation
import os

// The running app's snapshot socket: a Unix domain socket only its user can
// reach (a 0700 directory, a 0600 socket, and the peer's uid checked on
// every connection). A client writes one line of JSON, a request, and reads
// one line of JSON, the snapshot or an error, and the app closes the
// connection. A request returns what the app already holds and starts no
// sampling; only `refresh` runs a round now, for hosts whose reading is
// older than asked, at most once every few seconds per host. While nobody
// connects the socket costs nothing: its listener is a dispatch source that
// fires only for a connection.

/// One request to the snapshot socket.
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

/// The app's answer when it cannot give a snapshot.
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

public enum SnapshotSocket {
    /// `~/Library/Application Support/FleetBar/fleetbar.sock`, next to
    /// hosts.json; the user's temporary directory when that path is too
    /// long for a socket (103 bytes).
    public static var defaultPath: String {
        let directory = HostStore.defaultURL.deletingLastPathComponent().path(percentEncoded: false)
        let path = (directory.hasSuffix("/") ? directory : directory + "/") + "fleetbar.sock"
        if path.utf8.count <= maximumPathLength { return path }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let temporary = length > 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : NSTemporaryDirectory()
        return (temporary.hasSuffix("/") ? temporary : temporary + "/") + "fleetbar.sock"
    }

    /// sun_path holds 104 bytes with its terminating NUL.
    static let maximumPathLength = 103

    static func address(_ path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumPathLength else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    static func connect(_ descriptor: Int32, to address: sockaddr_un) -> Int32 {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func setTimeout(_ descriptor: Int32, _ seconds: Double) {
        var time = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    static func noSignalOnClosedPeer(_ descriptor: Int32) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Writes all of `data`; false when the peer is gone or too slow.
    static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }
}

public enum SnapshotServerError: Error, Equatable, Sendable {
    /// Another FleetBar answers on the socket.
    case inUse
    /// The path is taken by something that is not a socket, or the
    /// directory belongs to another user.
    case pathTaken(String)
    case pathTooLong
    case system(String, Int32)
}

/// The app's end of the snapshot socket. `handler` answers each request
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

    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "snapshot")

    public let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "local.fleetbar.snapshot", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var listener: Int32 = -1
        var source: (any DispatchSourceRead)?
        var connections: [Int32: Connection] = [:]
    }

    public init(path: String = SnapshotSocket.defaultPath, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    /// Binds the socket and starts listening. Refuses to take over a socket
    /// another FleetBar answers on; a stale one (nobody listening) is
    /// replaced.
    public func start() throws(SnapshotServerError) {
        guard let address = SnapshotSocket.address(path) else { throw .pathTooLong }
        try Self.prepareDirectory((path as NSString).deletingLastPathComponent)
        var status = stat()
        if lstat(path, &status) == 0 {
            guard status.st_mode & S_IFMT == S_IFSOCK else { throw .pathTaken(path) }
            if Self.answers(address) { throw .inUse }
            unlink(path)
        }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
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
        _ = fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK)
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(listener) }
        state.withLock { state in
            state.listener = listener
            state.source = source
        }
        source.resume()
        Self.logger.info("Serving snapshots on \(self.path, privacy: .public)")
    }

    /// Stops listening and removes the socket.
    public func stop() {
        let (source, connections) = state.withLock { state in
            defer {
                state.source = nil
                state.listener = -1
                state.connections = [:]
            }
            return (state.source, Array(state.connections.values))
        }
        guard let source else { return }
        source.cancel()
        connections.forEach { $0.finishOnQueue() }
        unlink(path)
    }

    /// The directory is the user's own and only theirs.
    static func prepareDirectory(_ directory: String) throws(SnapshotServerError) {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .system("mkdir", Int32((error as NSError).code))
        }
        var status = stat()
        guard stat(directory, &status) == 0 else { throw .system("stat", errno) }
        guard status.st_uid == getuid() else { throw .pathTaken(directory) }
        if status.st_mode & 0o777 != 0o700, chmod(directory, 0o700) != 0 {
            throw .system("chmod", errno)
        }
    }

    /// Whether a server listens at `address`.
    static func answers(_ address: sockaddr_un) -> Bool {
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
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
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                Self.logger.error("Refused a connection from uid \(uid)")
                close(client)
                continue
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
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
                    _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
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
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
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
            // Nothing more is read while the app answers.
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
    /// Nothing listens on the socket: the app is not running.
    case notRunning
    /// The app did not answer in time.
    case timedOut
    case failed(String)
}

/// The CLI's end of the snapshot socket.
public enum SnapshotClient {
    /// Sends `request` and returns the response line, within `timeout`
    /// seconds.
    public static func send(_ request: SnapshotRequest, to path: String, timeout: Double) -> Result<Data, SnapshotClientError> {
        guard let address = SnapshotSocket.address(path) else { return .failure(.notRunning) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failure(.failed("socket: \(String(cString: strerror(errno)))")) }
        defer { close(descriptor) }
        SnapshotSocket.noSignalOnClosedPeer(descriptor)
        SnapshotSocket.setTimeout(descriptor, timeout)
        guard SnapshotSocket.connect(descriptor, to: address) == 0 else {
            return errno == ENOENT || errno == ECONNREFUSED ? .failure(.notRunning) : .failure(.failed("connect: \(String(cString: strerror(errno)))"))
        }
        guard SnapshotSocket.writeAll(descriptor, request.line) else {
            return .failure(errno == EAGAIN ? .timedOut : .failed("write: \(String(cString: strerror(errno)))"))
        }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return .failure(errno == EAGAIN ? .timedOut : .failed("read: \(String(cString: strerror(errno)))"))
            }
            if count == 0 { break }
            response.append(contentsOf: chunk[0 ..< count])
            if response.last == UInt8(ascii: "\n") { break }
            if response.count > 64 << 20 { return .failure(.failed("response too large")) }
        }
        guard let newline = response.firstIndex(of: UInt8(ascii: "\n")) else {
            return response.isEmpty ? .failure(.failed("the app closed the connection without an answer")) : .success(response)
        }
        return .success(response[response.startIndex ..< newline])
    }
}
