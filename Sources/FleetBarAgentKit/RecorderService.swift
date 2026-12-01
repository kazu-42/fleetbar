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

/// Where the recorder keeps its files on a server.
public enum RecorderPaths {
    /// `~/.local/state/fleetbar` on Linux (XDG's state directory),
    /// `~/Library/Application Support/fleetbar-agent` on a Mac.
    public static func state(home: String = FleetSystem.home, darwin: Bool = FleetSystem.isDarwin) -> String {
        darwin ? home + "/Library/Application Support/fleetbar-agent" : home + "/.local/state/fleetbar"
    }

    /// The ten-minute buckets, as `HistoryFiles` lays them out.
    public static func history(home: String = FleetSystem.home, darwin: Bool = FleetSystem.isDarwin) -> String {
        state(home: home, darwin: darwin) + "/history"
    }

    /// The recorder's socket: only this user reaches it (a 0700 folder, a
    /// 0600 socket, the peer's uid checked).
    public static func socket(home: String = FleetSystem.home, darwin: Bool = FleetSystem.isDarwin) -> String {
        let path = state(home: home, darwin: darwin) + "/recorder.sock"
        if path.utf8.count <= SnapshotSocket.maximumPathLength { return path }
        return "/tmp/fleetbar-\(getuid())/recorder.sock"
    }
}

/// What the recorder says about itself.
public struct RecorderStatus: Codable, Sendable, Equatable {
    /// The agent's version the recorder runs.
    public var version: String
    /// Seconds between readings.
    public var interval: Int
    /// The newest bucket's start, in seconds since 1970; nil before the
    /// first.
    public var newest: Int64?
    /// Buckets not written yet.
    public var pending: Int
    /// When the recorder started, in seconds since 1970.
    public var started: Int64

    public init(version: String, interval: Int, newest: Int64?, pending: Int, started: Int64) {
        self.version = version
        self.interval = interval
        self.newest = newest
        self.pending = pending
        self.started = started
    }
}

/// Asks a running recorder over its socket.
public enum RecorderClient {
    public enum Command: String, Sendable {
        /// Write the pending buckets, then answer.
        case flush
        case status
    }

    /// The recorder's answer; nil when none runs or it does not answer in
    /// `timeout` seconds.
    public static func ask(_ command: Command, path: String = RecorderPaths.socket(), timeout: Double = 5) -> RecorderStatus? {
        guard let address = SnapshotSocket.address(path) else { return nil }
        let descriptor = SnapshotSocket.makeSocket()
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        SnapshotSocket.noSignalOnClosedPeer(descriptor)
        SnapshotSocket.setTimeout(descriptor, timeout)
        guard SnapshotSocket.connect(descriptor, to: address) == 0,
              SnapshotSocket.writeAll(descriptor, Data((command.rawValue + "\n").utf8))
        else {
            return nil
        }
        var reply: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 512)
        while reply.count < 4_096, !reply.contains(UInt8(ascii: "\n")) {
            let count = SnapshotSocket.read(descriptor, into: &buffer)
            guard count > 0 else { break }
            reply += buffer[0 ..< count]
        }
        guard let newline = reply.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        return try? AgentLines.decode(RecorderStatus.self, from: String(decoding: reply[..<newline], as: UTF8.self))
    }
}

/// `fleetbar-agent record`: reads the host every `interval` seconds (ten
/// minutes; a shorter one only for tests) on a timer with a generous
/// leeway, so the system may fold its wake-ups into others', keeps the
/// buckets in memory and appends them to the history files once an hour,
/// on SIGTERM or SIGINT, and when asked on its socket. It opens no port:
/// the socket is a file only this user reaches.
public final class RecorderService: @unchecked Sendable {
    /// Ten-minute buckets are kept about this long.
    public static let retention: TimeInterval = 8 * 86_400
    public static let defaultInterval = 600
    /// A reading this long after its boundary still belongs to it.
    static let offset: TimeInterval = 5

    public let interval: Int
    private let files: HistoryFiles
    private let socketPath: String
    private let read: @Sendable () -> RecorderSample
    private let log: @Sendable (String) -> Void
    /// Ends the process once SIGTERM or SIGINT has written the history
    /// (the tests look instead).
    private let quit: @Sendable (Int32) -> Void
    private let queue = DispatchQueue(label: "local.fleetbar.recorder", qos: .background)
    // Touched only on `queue`.
    private var recorder = HistoryRecorder()
    private var buffer = RecorderBuffer()
    private var sources: [any DispatchSourceProtocol] = []
    private var listener: Int32 = -1
    private let started = Date()

    public init(
        interval: Int = RecorderService.defaultInterval,
        directory: String = RecorderPaths.history(),
        socketPath: String = RecorderPaths.socket(),
        log: @escaping @Sendable (String) -> Void,
        quit: @escaping @Sendable (Int32) -> Void = { exit($0) },
        read: @escaping @Sendable () -> RecorderSample
    ) {
        self.interval = interval
        files = HistoryFiles(directory: directory)
        self.socketPath = socketPath
        self.log = log
        self.quit = quit
        self.read = read
    }

    /// The interval `FLEETBAR_RECORDER_INTERVAL` asks for (a test's, 10 to
    /// 600 seconds), or ten minutes.
    public static func interval(environment: [String: String]) -> Int {
        guard let text = environment["FLEETBAR_RECORDER_INTERVAL"], let value = Int(text), (10 ... defaultInterval).contains(value) else {
            return defaultInterval
        }
        return value
    }

    /// Starts reading, the socket and (for the service) the signal
    /// handlers. The caller then parks the main thread (`dispatchMain`).
    public func start(handlesSignals: Bool = true) throws(SnapshotServerError) {
        try openSocket()
        queue.sync {
            buffer = RecorderBuffer(newest: files.read(.tenMinutes, since: Date().addingTimeInterval(-Self.retention)).last?.start)
            // The first reading is the counters' baseline.
            _ = recorder.record(read())
        }
        for number in handlesSignals ? [SIGTERM, SIGINT] : [] {
            // Dispatch, not the default action, handles them.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in self?.stop(number) }
            source.resume()
            sources.append(source)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let now = Date().timeIntervalSince1970
        let step = Double(interval)
        let next = ((now / step).rounded(.down) + 1) * step + Self.offset
        timer.schedule(
            wallDeadline: .now() + (next - now),
            repeating: .seconds(interval),
            leeway: .seconds(max(1, min(60, interval / 10)))
        )
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        sources.append(timer)
        log("Recording every \(interval) s into \(files.directory)")
    }

    /// One reading: its bucket goes to the buffer, which is written when an
    /// hour is over.
    private func tick() {
        guard let bucket = recorder.record(read()) else { return }
        if buffer.add(bucket) {
            flush()
        }
    }

    /// Writes the pending buckets; on failure they stay for the next try.
    private func flush() {
        let buckets = buffer.take()
        guard !buckets.isEmpty else { return }
        do {
            try files.append(buckets) { _ in Self.retention }
        } catch {
            buffer.restore(buckets)
            log("Could not write the history: \(error)")
        }
    }

    private var status: RecorderStatus {
        RecorderStatus(
            version: AgentProtocol.version,
            interval: interval,
            newest: buffer.newest.map { Int64($0.timeIntervalSince1970) },
            pending: buffer.pending.count,
            started: Int64(started.timeIntervalSince1970)
        )
    }

    /// SIGTERM or SIGINT, on the queue: the pending buckets are written and
    /// the socket goes, then the process ends. (Already on the queue: a
    /// `queue.sync` here would trap, and the buckets would be lost.)
    private func stop(_ number: Int32) {
        flushAndClose()
        log("Stopped by signal \(number); the history is written")
        quit(0)
    }

    private func flushAndClose() {
        flush()
        if listener >= 0 {
            unlink(socketPath)
        }
    }

    /// The same from another thread (the tests).
    func flushForExit() {
        queue.sync { flushAndClose() }
    }

    /// One reading now, as the timer takes it (for the tests).
    func tickNow() {
        queue.sync { tick() }
    }

    /// Stops the timer and the socket (for the tests; the service ends by
    /// its signal).
    func stop() {
        queue.sync {
            if listener >= 0 {
                unlink(socketPath)
                listener = -1
            }
            sources.forEach { $0.cancel() }
            sources.removeAll()
        }
    }

    // MARK: The socket

    private func openSocket() throws(SnapshotServerError) {
        guard let address = SnapshotSocket.address(socketPath) else { throw .pathTooLong }
        try SnapshotServer.prepareDirectory(FleetSystem.directory(of: socketPath))
        var status = stat()
        if lstat(socketPath, &status) == 0 {
            guard SnapshotSocket.isSocket(status.st_mode) else { throw .pathTaken(socketPath) }
            // Another recorder answers there: one is enough.
            if SnapshotServer.answers(address) { throw .inUse }
            unlink(socketPath)
        }
        let descriptor = SnapshotSocket.makeSocket()
        guard descriptor >= 0 else { throw .system("socket", errno) }
        var bound = address
        let result = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(socketPath, 0o600) == 0, listen(descriptor, 8) == 0 else {
            let error = errno
            close(descriptor)
            unlink(socketPath)
            throw .system("listen", error)
        }
        SnapshotSocket.setNonBlocking(descriptor, true)
        SnapshotSocket.closeOnExec(descriptor)
        listener = descriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        // The descriptor is closed once dispatch has let go of it.
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sources.append(source)
    }

    /// Answers each waiting client: one command line in, one status line
    /// out. A client gets two seconds to send its line.
    private func acceptPending() {
        guard listener >= 0 else { return }
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            defer { close(client) }
            guard let uid = SnapshotSocket.peerUID(client), uid == getuid() else { continue }
            SnapshotSocket.closeOnExec(client)
            SnapshotSocket.noSignalOnClosedPeer(client)
            SnapshotSocket.setTimeout(client, 2)
            var line: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 64)
            while line.count <= 16, !line.contains(UInt8(ascii: "\n")) {
                let count = SnapshotSocket.read(client, into: &buffer)
                guard count > 0 else { break }
                line += buffer[0 ..< count]
            }
            guard let newline = line.firstIndex(of: UInt8(ascii: "\n")),
                  let command = RecorderClient.Command(rawValue: String(decoding: line[..<newline], as: UTF8.self))
            else {
                continue
            }
            if command == .flush {
                flush()
            }
            _ = SnapshotSocket.writeAll(client, Data((AgentLines.encode(status) + "\n").utf8))
        }
    }
}
