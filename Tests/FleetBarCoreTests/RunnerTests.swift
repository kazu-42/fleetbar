import FleetBarCore
import Foundation
import Testing

@Suite struct ProcessRunnerTests {
    @Test func returnsStandardOutput() async {
        #expect(await ProcessRunner.run("/bin/echo", arguments: ["hello"], timeout: 5) == "hello\n")
    }

    @Test func keepsOutputWhateverTheExitStatus() async {
        // The monitor script's last command may fail without spoiling the
        // sections before it.
        #expect(await ProcessRunner.run("/bin/sh", arguments: ["-c", "echo partial; exit 3"], timeout: 5) == "partial\n")
    }

    @Test func standardErrorAndInputAreNotCaptured() async {
        let output = await ProcessRunner.run("/bin/sh", arguments: ["-c", "echo err >&2; cat; echo done"], timeout: 5)
        #expect(output == "done\n")
    }

    @Test func aMissingProgramReturnsNothing() async {
        #expect(await ProcessRunner.run("/no/such/program", arguments: [], timeout: 5) == "")
    }

    @Test func everyStartedProcessIsCounted() async {
        // Other tests start processes too, so the count can only grow by
        // at least one.
        let before = ProcessRunner.launchCount
        #expect(await ProcessRunner.run("/usr/bin/true", arguments: [], timeout: 5) == "")
        #expect(ProcessRunner.launchCount >= before + 1)
    }

    @Test func aTimeoutReturnsNothingPromptly() async {
        let clock = ContinuousClock()
        let start = clock.now
        let output = await ProcessRunner.run("/bin/sh", arguments: ["-c", "echo early; sleep 30"], timeout: 0.5)
        #expect(output == "")
        #expect(clock.now - start < .seconds(5))
    }

    @Test func aTimeoutAlsoStopsWhatTheShellStarted() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "fleetbar-orphan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        // The background child keeps standard output open; it must die with
        // its process group instead of writing the marker later.
        let script = "(sleep 2; touch '\(marker.path)') & sleep 30"
        #expect(await ProcessRunner.run("/bin/sh", arguments: ["-c", script], timeout: 0.5) == "")
        try await Task.sleep(for: .seconds(3))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func cancellationStopsTheProcess() async {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task {
            await ProcessRunner.run("/bin/sleep", arguments: ["30"], timeout: 60)
        }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        #expect(await task.value == "")
        #expect(clock.now - start < .seconds(5))
    }
}

@Suite struct CommandRunnerTests {
    @Test func sshIsNonInteractiveAndSharesOneConnection() {
        let arguments = CommandRunner.sshArguments(alias: "build-vm", controlPath: "/tmp/fb/cm-%C")
        let options = stride(from: 0, to: arguments.count - 2, by: 2).map { arguments[$0 + 1] }
        #expect(options == [
            "BatchMode=yes", "ConnectTimeout=5", "ServerAliveInterval=30", "ServerAliveCountMax=2",
            "ControlMaster=auto", "ControlPath=/tmp/fb/cm-%C", "ControlPersist=300", "LogLevel=ERROR",
        ])
        #expect(arguments.suffix(2) == ["--", "build-vm"])
    }

    @Test func sshNeverRelaxesHostKeyChecking() {
        for controlPath in ["/tmp/fb/cm-%C", nil] {
            let arguments = CommandRunner.sshArguments(alias: "build-vm", controlPath: controlPath)
            #expect(!arguments.contains { $0.localizedCaseInsensitiveContains("StrictHostKeyChecking") })
            #expect(!arguments.contains { $0.localizedCaseInsensitiveContains("KnownHostsFile") })
        }
    }

    @Test func withoutAControlPathThereIsNoMultiplexing() {
        let arguments = CommandRunner.sshArguments(alias: "build-vm", controlPath: nil)
        #expect(!arguments.contains { $0.hasPrefix("Control") })
    }

    @Test func theControlPathMustFitASocketAddress() {
        #expect(CommandRunner.controlPath(in: URL(filePath: "/Users/someone/Library/Caches/FleetBar")) == "/Users/someone/Library/Caches/FleetBar/cm-%C")
        let long = URL(filePath: "/Users/" + String(repeating: "x", count: 40) + "/Library/Caches/FleetBar")
        #expect(CommandRunner.controlPath(in: long) == nil)
        #expect(CommandRunner.controlPath(in: URL(filePath: "/Users/with space/Caches")) == nil)
    }

    @Test func theLocalRunnerUsesTheShell() async {
        #expect(await CommandRunner.local()("echo $((6 * 7))") == "42\n")
    }

    @Test func eachHostGetsItsRunner() async {
        let local = CommandRunner.runner(for: .thisMac, controlDirectory: nil)
        #expect(await local("echo local") == "local\n")
    }
}
