import Foundation
import os

/// Runs one program and returns what it printed on standard output, within
/// a time limit. Nothing here blocks a thread while waiting: the process
/// starts on a utility dispatch queue, output arrives through a
/// readability handler and a dispatch timer ends a call that runs too long.
/// A probe stuck in the kernel (a `df` on a dead mount, a half-open ssh
/// connection) therefore never holds the caller, the cooperative pool or a
/// dispatch thread.
public enum ProcessRunner {
    static let queue = DispatchQueue(label: "local.fleetbar.process", qos: .utility, attributes: .concurrent)
    static let logger = Logger(subsystem: "local.fleetbar.FleetBar", category: "process")
    /// How long a process that was asked to quit gets before SIGKILL.
    static let killGrace: TimeInterval = 2
    private static let launches = OSAllocatedUnfairLock(initialState: 0)

    /// Processes started so far by this process, for `--bench`.
    public static var launchCount: Int {
        launches.withLock { $0 }
    }

    /// Told the path of every program `run` is asked to start from the task
    /// that set it, or one of its child tasks. The tests use it to show
    /// that reading this Mac starts no process.
    @TaskLocal public static var launchObserver: (@Sendable (String) -> Void)?

    static func countLaunch() {
        launches.withLock { $0 += 1 }
    }

    /// Standard output of `executable` run with `arguments`, or "" when it
    /// could not start, timed out or the task was cancelled. Standard input
    /// and error are /dev/null. The output counts whatever the exit status:
    /// a missing tool fails the monitor script's last command, not the
    /// sections before it, and the parsers judge each section on its own.
    public static func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> String {
        launchObserver?(executable)
        let call = ProcessCall(executable: executable, arguments: arguments)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                call.start(timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            call.stop()
        }
    }
}

/// One run of one process. Its continuation is resumed exactly once: at end
/// of file, on a launch failure, or when the call is stopped.
private final class ProcessCall: Sendable {
    private struct State {
        var continuation: CheckedContinuation<String, Never>?
        var output = Data()
        var stopped = false
        var timer: (any DispatchSourceTimer)?
    }

    private let process = Process()
    private let pipe = Pipe()
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(executable: String, arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
    }

    func start(timeout: TimeInterval, continuation: CheckedContinuation<String, Never>) {
        let stopped = state.withLock { state in
            state.continuation = continuation
            return state.stopped
        }
        if stopped {
            finish(with: "")
        } else {
            ProcessRunner.queue.async { self.launch(timeout: timeout) }
        }
    }

    /// Ends the call now (timeout or cancellation): the caller gets "" and
    /// the process group is asked to quit.
    func stop() {
        let (continuation, timer) = state.withLock { state in
            state.stopped = true
            defer {
                state.continuation = nil
                state.timer = nil
            }
            return (state.continuation, state.timer)
        }
        timer?.cancel()
        guard let continuation else { return }
        pipe.fileHandleForReading.readabilityHandler = nil
        terminate()
        continuation.resume(returning: "")
    }

    private func launch(timeout: TimeInterval) {
        guard !state.withLock({ $0.stopped }) else { return }
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                // End of file: every writer is gone. Left installed, the
                // handler would be called again and again.
                handle.readabilityHandler = nil
                finish(with: nil)
            } else {
                state.withLock { $0.output.append(chunk) }
            }
        }
        // Holds this call, and so the Process, until the child is reaped;
        // clearing the handler breaks that cycle.
        process.terminationHandler = { [self] _ in
            process.terminationHandler = nil
        }
        do {
            try process.run()
            ProcessRunner.countLaunch()
        } catch {
            ProcessRunner.logger.error("Could not start \(self.process.executableURL?.path ?? "", privacy: .public): \(error.localizedDescription, privacy: .public)")
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            finish(with: "")
            return
        }

        let timer = DispatchSource.makeTimerSource(queue: ProcessRunner.queue)
        // The leeway lets the system fold this wake-up into another one.
        timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(Int(timeout * 100)))
        timer.setEventHandler { [self] in stop() }
        timer.resume()
        let (finished, stopped) = state.withLock { state in
            if state.continuation != nil { state.timer = timer }
            return (state.continuation == nil, state.stopped)
        }
        if finished { timer.cancel() }
        // stop() ran while the process was starting and could not signal it.
        if stopped { terminate() }
    }

    /// Hands the output over once: `text`, or everything read when nil.
    private func finish(with text: String?) {
        let (continuation, timer, output) = state.withLock { state in
            defer {
                state.continuation = nil
                state.timer = nil
            }
            return (state.continuation, state.timer, state.output)
        }
        timer?.cancel()
        continuation?.resume(returning: text ?? String(decoding: output, as: UTF8.self))
    }

    private func terminate() {
        let pid = process.processIdentifier
        // processIdentifier is 0 before launch, and kill(0) or kill(-0)
        // would signal FleetBar's own process group.
        guard pid > 0, process.isRunning else { return }
        // Foundation starts each child as the leader of its own process
        // group, so signalling the group also stops what a shell started.
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        ProcessRunner.queue.asyncAfter(deadline: .now() + ProcessRunner.killGrace) { [self] in
            if process.isRunning { kill(target, SIGKILL) }
        }
    }
}

/// What a finished program left: its exit status (nil when it could not
/// start, timed out or was killed by a signal) and both outputs.
public struct ProcessResult: Sendable, Equatable {
    public var status: Int32?
    public var output: String
    public var errorOutput: String

    public init(status: Int32?, output: String, errorOutput: String = "") {
        self.status = status
        self.output = output
        self.errorOutput = errorOutput
    }
}

extension ProcessRunner {
    /// Runs `executable` with standard input read from `input` (or
    /// /dev/null) and returns its exit status and both outputs once it has
    /// exited, or after `timeout` with no status. For the agent's install,
    /// which needs to know whether each step worked.
    public static func capture(_ executable: String, arguments: [String], input: URL? = nil, timeout: TimeInterval) async -> ProcessResult {
        launchObserver?(executable)
        let call = CapturingCall(executable: executable, arguments: arguments)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { call.start(input: input, timeout: timeout, continuation: continuation) }
            }
        } onCancel: {
            call.stop()
        }
    }
}

/// One `ProcessRunner.capture`: finished once the process has exited and
/// both of its outputs have ended, or stopped by its timer.
private final class CapturingCall: Sendable {
    private struct State {
        var continuation: CheckedContinuation<ProcessResult, Never>?
        var output = Data()
        var errorOutput = Data()
        var openOutputs = 2
        var status: Int32?
        var exited = false
        var stopped = false
        var timer: (any DispatchSourceTimer)?
    }

    /// Output beyond this is dropped: the install's commands print a line.
    static let outputLimit = 1 << 20
    private let process = Process()
    private let outputPipe = Pipe()
    private let errorPipe = Pipe()
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(executable: String, arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        process.qualityOfService = .utility
    }

    func start(input: URL?, timeout: TimeInterval, continuation: CheckedContinuation<ProcessResult, Never>) {
        let stopped = state.withLock { state in
            state.continuation = continuation
            return state.stopped
        }
        guard !stopped else { return finish() }
        if let input {
            guard let handle = try? FileHandle(forReadingFrom: input) else {
                state.withLock { $0.exited = true; $0.openOutputs = 0 }
                return finish(errorText: "cannot read \(input.lastPathComponent)")
            }
            process.standardInput = handle
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        for (pipe, isError) in [(outputPipe, false), (errorPipe, true)] {
            pipe.fileHandleForReading.readabilityHandler = { [self] handle in
                let chunk = handle.availableData
                let done = state.withLock { state -> Bool in
                    if chunk.isEmpty {
                        state.openOutputs -= 1
                    } else if isError {
                        if state.errorOutput.count < Self.outputLimit { state.errorOutput.append(chunk) }
                    } else if state.output.count < Self.outputLimit {
                        state.output.append(chunk)
                    }
                    return state.openOutputs == 0 && state.exited
                }
                if chunk.isEmpty { handle.readabilityHandler = nil }
                if done { finish() }
            }
        }
        process.terminationHandler = { [self] process in
            let status = process.terminationReason == .exit ? process.terminationStatus : nil
            let done = state.withLock { state -> Bool in
                state.status = status
                state.exited = true
                return state.openOutputs == 0
            }
            process.terminationHandler = nil
            if done { finish() }
        }
        do {
            try process.run()
            ProcessRunner.countLaunch()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            state.withLock { $0.exited = true; $0.openOutputs = 0 }
            return finish(errorText: error.localizedDescription)
        }
        let timer = DispatchSource.makeTimerSource(queue: ProcessRunner.queue)
        timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(Int(timeout * 100)))
        timer.setEventHandler { [self] in stop() }
        timer.resume()
        let finished = state.withLock { state in
            if state.continuation != nil { state.timer = timer }
            return state.continuation == nil
        }
        if finished { timer.cancel() }
    }

    /// Ends the call now: no status, and the process is asked to quit.
    func stop() {
        let running = state.withLock { state in
            state.stopped = true
            state.status = nil
            return !state.exited
        }
        if running, process.processIdentifier > 0, process.isRunning {
            let pid = process.processIdentifier
            kill(pid, SIGTERM)
            ProcessRunner.queue.asyncAfter(deadline: .now() + ProcessRunner.killGrace) { [self] in
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        finish()
    }

    private func finish(errorText: String? = nil) {
        let (continuation, timer, result) = state.withLock { state in
            defer {
                state.continuation = nil
                state.timer = nil
            }
            let result = ProcessResult(
                status: state.stopped ? nil : state.status,
                output: String(decoding: state.output, as: UTF8.self),
                errorOutput: errorText ?? String(decoding: state.errorOutput, as: UTF8.self)
            )
            return (state.continuation, state.timer, result)
        }
        timer?.cancel()
        continuation?.resume(returning: result)
    }
}
