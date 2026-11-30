import FleetBarAgentKit
import Foundation
import os

/// What an agent's channel gave on one read.
public enum AgentLine: Sendable, Equatable {
    case line(String)
    case timedOut
    /// Its output ended: the agent exited or the connection is gone.
    case ended
}

/// How a channel ended: ssh's exit status (the agent's, or 255 for a
/// connection that failed) and what it wrote to standard error.
public struct ChannelEnd: Sendable, Equatable {
    public var status: Int32?
    public var errorOutput: String

    public init(status: Int32?, errorOutput: String = "") {
        self.status = status
        self.errorOutput = errorOutput
    }
}

/// One running `fleetbar-agent stream` on a host.
public protocol AgentChannel: AnyObject, Sendable {
    /// Writes one request line (or several, split by newlines) at once;
    /// false when the channel is gone. Safe from any thread: one call's
    /// lines are never interleaved with another's.
    func send(_ line: String) -> Bool
    /// The next line, or `.timedOut` after `timeout` seconds. Event lines
    /// (`{"event":…}`) never come here: they go to the event handler.
    func readLine(timeout: Double) async -> AgentLine
    /// Ends the agent's input, so it exits, and waits for ssh to exit.
    func close() async -> ChannelEnd
    /// Where the agent's events go from now on (nil: nowhere).
    func setEventHandler(_ handler: (@Sendable (AgentEvent) -> Void)?)
}

public extension AgentChannel {
    func setEventHandler(_ handler: (@Sendable (AgentEvent) -> Void)?) {}
}

/// What the agent's sampler needs of a host: a fixed script run on it, and
/// the agent's stream.
public protocol AgentRemote: Sendable {
    /// Runs a POSIX sh script on the host, with `input` as its standard
    /// input.
    func run(_ script: String, input: URL?) async -> ProcessResult
    /// Starts `fleetbar-agent stream`; nil when ssh could not start.
    func startStream() -> (any AgentChannel)?
}

/// A host's agent over the same ssh master connection as its rounds.
public struct SSHAgentRemote: AgentRemote {
    /// The agent, started through /bin/sh whatever the login shell is.
    public static let streamCommand = #"/bin/sh -c 'exec "$HOME/.local/bin/fleetbar-agent" stream'"#
    /// An upload of the agent may take a while on a slow link.
    static let uploadTimeout: TimeInterval = 180

    let arguments: [String]

    public init(alias: String, controlPath: String?) {
        // No terminal: the channel carries lines both ways.
        arguments = ["-T"] + CommandRunner.sshArguments(alias: alias, controlPath: controlPath)
    }

    public func run(_ script: String, input: URL?) async -> ProcessResult {
        await ProcessRunner.capture(
            "/usr/bin/ssh",
            arguments: arguments + [Self.posix(script)],
            input: input,
            timeout: input == nil ? CommandRunner.timeout : Self.uploadTimeout
        )
    }

    public func startStream() -> (any AgentChannel)? {
        SSHAgentChannel.start("/usr/bin/ssh", arguments: arguments + [Self.streamCommand])
    }

    /// `script` for /bin/sh, under any login shell: one single-quoted word.
    static func posix(_ script: String) -> String {
        "/bin/sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The ssh process running a host's agent, its input and output as lines.
/// Nothing waits on a thread: output arrives through a readability
/// handler, a read's timeout is a dispatch timer that a line cancels, and
/// the exit through the termination handler.
final class SSHAgentChannel: AgentChannel, @unchecked Sendable {
    private struct Waiter {
        var id: Int
        var continuation: CheckedContinuation<AgentLine, Never>
        var timer: any DispatchSourceTimer
    }

    private struct State {
        var buffer = Data()
        var lines: [String] = []
        var events: (@Sendable (AgentEvent) -> Void)?
        var ended = false
        var waiter: Waiter?
        var nextWaiter = 0
        var errorOutput = Data()
        var status: Int32?
        var exited = false
        var exitWaiters: [CheckedContinuation<Void, Never>] = []
    }

    /// A reply longer than this is no reply: the channel ends.
    static let lineLimit = 8 << 20
    static let errorLimit = 4096
    private static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "agent")

    private let process = Process()
    /// Holds a send's lines together: a push from the main actor may meet
    /// a round's request.
    private let sending = NSLock()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(executable: String, arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        process.qualityOfService = .utility
    }

    static func start(_ executable: String, arguments: [String]) -> SSHAgentChannel? {
        ProcessRunner.launchObserver?(executable)
        let channel = SSHAgentChannel(executable: executable, arguments: arguments)
        return channel.launch() ? channel : nil
    }

    private func launch() -> Bool {
        // A write to an agent that is gone fails with EPIPE instead of
        // raising SIGPIPE, which would end FleetBar.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            self?.received(chunk)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.state.withLock { state in
                if state.errorOutput.count < Self.errorLimit { state.errorOutput.append(chunk.prefix(Self.errorLimit)) }
            }
        }
        // Holds the channel until ssh has exited and been reaped.
        process.terminationHandler = { [self] process in
            let status = process.terminationReason == .exit ? process.terminationStatus : nil
            let waiters = state.withLock { state in
                state.status = status
                state.exited = true
                defer { state.exitWaiters = [] }
                return state.exitWaiters
            }
            process.terminationHandler = nil
            waiters.forEach { $0.resume() }
        }
        do {
            try process.run()
            ProcessRunner.countLaunch()
            return true
        } catch {
            Self.logger.error("Could not start ssh for an agent: \(error.localizedDescription, privacy: .public)")
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            return false
        }
    }

    private func received(_ chunk: Data) {
        let (resume, events, handler): ((Waiter, AgentLine)?, [AgentEvent], (@Sendable (AgentEvent) -> Void)?) = state.withLock { state in
            var events: [AgentEvent] = []
            if chunk.isEmpty {
                state.ended = true
            } else {
                state.buffer.append(chunk)
                while let newline = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: state.buffer[state.buffer.startIndex ..< newline], as: UTF8.self)
                    state.buffer.removeSubrange(state.buffer.startIndex ... newline)
                    if AgentEvent.isEvent(line) {
                        // An event that cannot be read is dropped: it asks
                        // for nothing FleetBar would do.
                        if let event = AgentEvent.parse(line) { events.append(event) }
                    } else {
                        state.lines.append(line)
                    }
                }
                if state.buffer.count > Self.lineLimit {
                    state.buffer.removeAll()
                    state.ended = true
                }
            }
            let handler = state.events
            guard let waiter = state.waiter else { return (nil, events, handler) }
            if !state.lines.isEmpty {
                state.waiter = nil
                return ((waiter, .line(state.lines.removeFirst())), events, handler)
            }
            if state.ended {
                state.waiter = nil
                return ((waiter, .ended), events, handler)
            }
            return (nil, events, handler)
        }
        if let (waiter, line) = resume {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: line)
        }
        if let handler {
            events.forEach(handler)
        }
    }

    func setEventHandler(_ handler: (@Sendable (AgentEvent) -> Void)?) {
        state.withLock { $0.events = handler }
    }

    func send(_ line: String) -> Bool {
        sending.lock()
        defer { sending.unlock() }
        let bytes = Array((line + "\n").utf8)
        let descriptor = input.fileHandleForWriting.fileDescriptor
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    func readLine(timeout: Double) async -> AgentLine {
        let id = state.withLock { state in
            defer { state.nextWaiter += 1 }
            return state.nextWaiter
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: AgentLine? = state.withLock { state in
                    if !state.lines.isEmpty { return .line(state.lines.removeFirst()) }
                    if state.ended { return .ended }
                    let timer = DispatchSource.makeTimerSource(queue: ProcessRunner.queue)
                    // A line cancels it, so it wakes nothing in a round
                    // that answers.
                    timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(Int(timeout * 100)))
                    timer.setEventHandler { [weak self] in self?.expire(id) }
                    state.waiter = Waiter(id: id, continuation: continuation, timer: timer)
                    timer.resume()
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            expire(id)
        }
    }

    private func expire(_ id: Int) {
        let waiter: Waiter? = state.withLock { state in
            guard let waiter = state.waiter, waiter.id == id else { return nil }
            state.waiter = nil
            return waiter
        }
        guard let waiter else { return }
        waiter.timer.cancel()
        waiter.continuation.resume(returning: .timedOut)
    }

    func close() async -> ChannelEnd {
        try? input.fileHandleForWriting.close()
        if !(await waitForExit(seconds: 3)) {
            terminate(SIGTERM)
            if !(await waitForExit(seconds: 2)) {
                terminate(SIGKILL)
                _ = await waitForExit(seconds: 2)
            }
        }
        return state.withLock { state in
            ChannelEnd(status: state.status, errorOutput: String(decoding: state.errorOutput, as: UTF8.self))
        }
    }

    private func terminate(_ signal: Int32) {
        let pid = process.processIdentifier
        guard pid > 0, process.isRunning else { return }
        kill(pid, signal)
    }

    /// True once ssh has exited, false after `seconds` without.
    private func waitForExit(seconds: Double) async -> Bool {
        if state.withLock({ $0.exited }) { return true }
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state in
                if state.exited { return true }
                state.exitWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
                return
            }
            ProcessRunner.queue.asyncAfter(deadline: .now() + seconds) { [self] in
                let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                    guard !state.exited else { return [] }
                    defer { state.exitWaiters = [] }
                    return state.exitWaiters
                }
                if !waiters.isEmpty { timedOut.withLock { $0 = true } }
                waiters.forEach { $0.resume() }
            }
        }
        return !timedOut.withLock { $0 } && state.withLock { $0.exited }
    }

    deinit {
        // A channel dropped without close(): its input ends, so the agent
        // and ssh exit on their own.
        try? input.fileHandleForWriting.close()
    }
}
