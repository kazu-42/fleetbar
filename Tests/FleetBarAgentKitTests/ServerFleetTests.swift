@testable import FleetBarAgentKit
import Foundation
import Testing

/// fleetbar on a server: with and without the Mac's stream, with a stale
/// snapshot, with its own reading merged in, and --refresh over the
/// channel, against a real socket of the test's own.
@Suite(.serialized) struct ServerFleetTests {
    /// A short directory of its own (a socket path holds 103 bytes).
    private let directory = "/tmp/fbsrv-\(getpid())-\(UInt32.random(in: 0 ... .max))"
    private var socket: String { directory + "/sock/fleetbar.sock" }
    private var home: String { directory + "/home" }

    /// This host now: 8 cores, a load of 1.
    static let reading = FleetReading(
        kernel: "Linux", release: "Ubuntu 24.04 LTS", date: Date(), cpuPercent: 12.5,
        logicalCores: 8, load1: 1, load5: 0.75, load15: 0.5,
        memoryTotalBytes: 32 * 1_073_741_824, memoryUsedBytes: 8 * 1_073_741_824, memoryAvailableBytes: 24 * 1_073_741_824,
        swapUsedBytes: 0, swapTotalBytes: 0,
        disks: [FleetSnapshot.Disk(mount: "/", totalBytes: 100_000_000_000, freeBytes: 60_000_000_000)],
        receiveBytesPerSecond: 100, transmitBytesPerSecond: 50
    )

    private func backend(reading: FleetReading? = Self.reading, path: String = "/usr/bin:/bin") -> ServerBackend {
        var backend = ServerBackend(socketPath: socket, home: home, hostname: "build-01", stdoutIsTerminal: false, environment: ["PATH": path]) { _ in reading }
        backend.timeout = 2
        return backend
    }

    /// The Mac's line as it reaches "Build VM": this host, the Mac and a
    /// Mac over SSH, read 5-10 s before the line was made.
    private func line(interval: Double = 30, refreshed: Int? = nil, macFreeCores: Double = 7.5) -> FleetLine {
        // The Mac's clock: the hosts' ages are taken against it alone.
        FleetLine(generatedAt: FleetLineTests.now, you: "Build VM", appVersion: FleetBarVersion.current, intervalSeconds: interval, refreshed: refreshed, hosts: [
            FleetLineTests.host("This Mac", kind: .macos, age: 5, freeCores: macFreeCores),
            FleetLineTests.host("Build VM", age: 10, freeCores: 2),
            FleetLineTests.host("Studio Mac", kind: .macos, age: 8, freeCores: 0.5),
        ].map { host in
            var host = host
            // The line's figures for this host must lose to its own reading.
            if host.name == "Build VM" { host.load = FleetSnapshot.Load(one: 14, five: 14, fifteen: 14) }
            return host
        })
    }

    private func feed(_ fleet: AgentFleet, _ line: FleetLine) throws {
        let text = try #require(line.text)
        #expect(fleet.receive(Array(text.dropFirst(FleetLine.prefix.count).utf8)) == nil)
    }

    private func run(_ arguments: [String], _ backend: ServerBackend) async throws -> (status: Int32, object: [String: Any], output: CLIOutput) {
        let output = await FleetCLI.run(arguments, backend: backend)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        #expect((object["meta"] as? [String: Any])?["exitCode"] as? Int == Int(output.status))
        return (output.status, object, output)
    }

    private func hosts(_ object: [String: Any]) -> [[String: Any]] {
        ((object["data"] as? [String: Any])?["hosts"] as? [[String: Any]]) ?? []
    }

    private func warnings(_ object: [String: Any]) -> [String] {
        (object["warnings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
    }

    private func errorCode(_ object: [String: Any]) -> String? {
        (object["error"] as? [String: Any])?["code"] as? String
    }

    // MARK: Without a stream

    @Test func withoutTheMacOnlyThisHostIsCurrent() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let backend = backend()
        var result = try await run(["status"], backend)
        #expect(result.status == 0)
        #expect(hosts(result.object).map { $0["name"] as? String } == ["build-01"])
        #expect(hosts(result.object).first?["source"] as? String == "self")
        #expect((result.object["data"] as? [String: Any])?["appRunning"] as? Bool == false)
        #expect(warnings(result.object) == ["MAC_NOT_CONNECTED"])
        let warning = try #require((result.object["warnings"] as? [[String: Any]])?.first)
        #expect((warning["hint"] as? String)?.contains("only this host's readings are current") == true)
        #expect(result.output.stderr.contains("only this host's readings are current"))
        // pick works over the hosts that are current: this one.
        result = try await run(["pick", "--cores", "2", "--memory", "2G"], backend)
        #expect(result.status == 0)
        #expect(((result.object["data"] as? [String: Any])?["best"] as? [String: Any])?["source"] as? String == "self")
        // Another host, or a refresh, needs the Mac: UNAVAILABLE.
        result = try await run(["status", "--refresh"], backend)
        #expect(result.status == 12 && errorCode(result.object) == "MAC_NOT_CONNECTED")
        result = try await run(["status", "--host", "This Mac"], backend)
        #expect(result.status == 12 && errorCode(result.object) == "MAC_NOT_CONNECTED")
        result = try await run(["status", "--host", "build-01"], backend)
        #expect(result.status == 0)
        result = try await run(["hosts"], backend)
        #expect(hosts(result.object).map { $0["name"] as? String } == ["build-01"])
        // doctor says the Mac is not connected.
        result = try await run(["doctor"], backend)
        #expect(result.status == 12 && errorCode(result.object) == "MAC_NOT_CONNECTED")
        let server = try #require((result.object["data"] as? [String: Any])?["server"] as? [String: Any])
        #expect(server["connected"] as? Bool == false && server["name"] as? String == "build-01")
    }

    // MARK: With a stream

    @Test func withTheMacTheFleetComesFromItsSnapshotAndThisHostFromItself() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let clock = Locked(1000.0)
        let fleet = AgentFleet(socketPath: socket, emit: { _ in true }, clock: { clock.withLock { $0 } })
        defer { fleet.stop() }
        try feed(fleet, line())
        clock.withLock { $0 += 20 }
        let backend = backend()
        var result = try await run(["status"], backend)
        #expect(result.status == 0 && warnings(result.object).isEmpty)
        let entries = hosts(result.object)
        #expect(entries.map { $0["name"] as? String } == ["This Mac", "Build VM", "Studio Mac"])
        #expect(entries.map { $0["source"] as? String } == ["fleet", "self", "fleet"])
        // This host from its own reading: 8 cores, a load of 1.
        #expect((entries[1]["headroom"] as? [String: Any])?["freeCores"] as? Double == 7)
        // Another's age: its age in the Mac's line, plus the time since.
        #expect(entries[0]["ageSeconds"] as? Double == 25)
        #expect(entries[0]["stale"] as? Bool == false)
        #expect((entries[0]["memory"] as? [String: Any])?["usedBytes"] == nil)
        #expect((result.object["data"] as? [String: Any])?["appRunning"] as? Bool == true)
        // This host by its hostname too.
        result = try await run(["status", "--host", "build-01"], backend)
        #expect(hosts(result.object).map { $0["source"] as? String } == ["self"])
        result = try await run(["status", "--host", "Nowhere"], backend)
        #expect(result.status == 5 && errorCode(result.object) == "HOST_NOT_FOUND")
        // pick weighs this host's fresh figures against the others'.
        result = try await run(["pick", "--cores", "4"], backend)
        let best = try #require((result.object["data"] as? [String: Any])?["best"] as? [String: Any])
        #expect(best["name"] as? String == "This Mac")
        result = try await run(["pick", "--cores", "7"], backend)
        #expect(((result.object["data"] as? [String: Any])?["best"] as? [String: Any])?["name"] as? String == "This Mac")
        result = try await run(["pick", "--cores", "7", "--exclude", "This Mac"], backend)
        #expect(((result.object["data"] as? [String: Any])?["best"] as? [String: Any])?["name"] as? String == "Build VM")
        result = try await run(["hosts"], backend)
        #expect(hosts(result.object).map { $0["source"] as? String } == ["fleet", "self", "fleet"])
    }

    @Test func doctorReportsTheConnectionAndWhatIsInstalled() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fleet = AgentFleet(socketPath: socket, emit: { _ in true })
        defer { fleet.stop() }
        try feed(fleet, line())
        // ~/.local/bin/fleetbar and both skill folders, as FleetBar installs them.
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/.local/bin/fleetbar", withDestinationPath: "/usr/bin/true")
        for folder in ServerPaths.skillFolders {
            try FileManager.default.createDirectory(atPath: home + "/" + folder, withIntermediateDirectories: true)
            try Data("---\nname: fleetbar\nmetadata:\n  version: \"2\"\n---\n".utf8).write(to: URL(fileURLWithPath: home + "/" + folder + "/SKILL.md"))
        }
        var result = try await run(["doctor"], backend(path: "/usr/bin:" + home + "/.local/bin"))
        #expect(result.status == 0)
        var data = try #require(result.object["data"] as? [String: Any])
        var server = try #require(data["server"] as? [String: Any])
        #expect(server["connected"] as? Bool == true && server["name"] as? String == "Build VM")
        #expect(server["intervalSeconds"] as? Double == 30)
        #expect((server["skills"] as? [[String: Any]])?.compactMap { $0["version"] as? String } == ["2", "2"])
        #expect((data["app"] as? [String: Any])?["version"] as? String == FleetBarVersion.current)
        // Off PATH, as non-interactive ssh shells leave ~/.local/bin, is a
        // warning with the full path to call.
        result = try await run(["doctor"], backend())
        #expect(result.status == 0)
        data = try #require(result.object["data"] as? [String: Any])
        let problems = try #require(data["problems"] as? [[String: Any]])
        #expect(problems.map { $0["code"] as? String } == ["CLI_NOT_ON_PATH"])
        #expect((problems.first?["hint"] as? String)?.contains(home + "/.local/bin/fleetbar") == true)
        server = try #require(data["server"] as? [String: Any])
        #expect(server["connected"] as? Bool == true)
    }

    @Test func aStaleSnapshotLeavesTheOthersStaleAndAQuietMacIsNotConnected() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let clock = Locked(1000.0)
        let fleet = AgentFleet(socketPath: socket, emit: { _ in true }, clock: { clock.withLock { $0 } })
        defer { fleet.stop() }
        try feed(fleet, line(interval: 60))
        // The Mac sends nothing for 130 s: older than --max-age, but within
        // three of its 60 s rounds.
        clock.withLock { $0 += 130 }
        let backend = backend()
        var result = try await run(["status"], backend)
        #expect(result.status == 0 && warnings(result.object).isEmpty)
        #expect(hosts(result.object).map { $0["stale"] as? Bool } == [true, false, true])
        result = try await run(["pick", "--cores", "1"], backend)
        let data = try #require(result.object["data"] as? [String: Any])
        #expect((data["best"] as? [String: Any])?["source"] as? String == "self")
        let reasons = (data["candidates"] as? [[String: Any]] ?? []).filter { $0["name"] as? String == "This Mac" }.compactMap { $0["reasons"] as? [String] }
        #expect(reasons == [["stale"]])
        // Past three rounds the Mac counts as gone.
        clock.withLock { $0 += 100 }
        result = try await run(["status"], backend)
        #expect(warnings(result.object) == ["MAC_NOT_CONNECTED"])
        #expect((result.object["data"] as? [String: Any])?["appRunning"] as? Bool == false)
        result = try await run(["status", "--refresh"], backend)
        #expect(result.status == 12 && errorCode(result.object) == "MAC_NOT_CONNECTED")
        result = try await run(["doctor"], backend)
        #expect(result.status == 12)
    }

    @Test func refreshAsksTheMacOverTheChannelAndWaitsForItsAnswer() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let events = Locked<[AgentEvent]>([])
        let fleet = AgentFleet(socketPath: socket, emit: { line in
            if let event = AgentEvent.parse(line) { events.withLock { $0.append(event) } }
            return true
        })
        defer { fleet.stop() }
        try feed(fleet, line(macFreeCores: 1))
        let backend = backend()
        let call = Task { await FleetCLI.run(["status", "--refresh"], backend: backend) }
        // The Mac gets the event, reads, and answers with a new line.
        var event: AgentEvent?
        for _ in 0 ..< 100 where event == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
            event = events.withLock { $0.first }
        }
        let asked = try #require(event)
        #expect(asked.hosts == nil)
        try feed(fleet, line(refreshed: asked.id, macFreeCores: 11))
        let output = await call.value
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        #expect(output.status == 0 && warnings(object).isEmpty)
        #expect((hosts(object).first?["headroom"] as? [String: Any])?["freeCores"] as? Double == 11)
        // Asked again within a few seconds: the answer is that one, at once.
        let again = try await run(["status", "--refresh"], backend)
        #expect(again.status == 0 && warnings(again.object).isEmpty)
        #expect(events.withLock { $0.count } == 1)
    }

    @Test func aRefreshTheMacDoesNotAnswerKeepsWhatItSent() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fleet = AgentFleet(socketPath: socket, emit: { _ in true })
        defer { fleet.stop() }
        try feed(fleet, line())
        var backend = backend()
        backend.refreshTimeout = 0.3
        let result = try await run(["status", "--refresh"], backend)
        #expect(result.status == 0)
        #expect(warnings(result.object) == ["REFRESH_INCOMPLETE"])
        #expect(hosts(result.object).count == 3)
    }

    // MARK: The socket

    @Test func theSocketIsTheUsersOnlyAndTheNewestStreamServesIt() async throws {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let older = AgentFleet(socketPath: socket, emit: { _ in true })
        defer { older.stop() }
        // Nothing is served before the Mac's first line.
        #expect(!FileManager.default.fileExists(atPath: socket))
        try feed(older, line())
        var status = stat()
        #expect(stat(FleetSystem.directory(of: socket), &status) == 0 && status.st_mode & 0o777 == 0o700)
        #expect(lstat(socket, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK && status.st_mode & 0o777 == 0o600)
        // A newer stream on the host (its Mac reconnected) takes the socket.
        let newer = AgentFleet(socketPath: socket, emit: { _ in true })
        var newLine = line()
        newLine.you = "Studio Mac"
        try feed(newer, newLine)
        var result = try await run(["status"], backend())
        #expect(hosts(result.object).first(where: { $0["source"] as? String == "self" })?["name"] as? String == "Studio Mac")
        // The older one leaves it be on its next line…
        try feed(older, line())
        result = try await run(["status"], backend())
        #expect(hosts(result.object).first(where: { $0["source"] as? String == "self" })?["name"] as? String == "Studio Mac")
        // …and serves again once the newer one has gone with its file.
        newer.stop()
        #expect(!FileManager.default.fileExists(atPath: socket))
        try feed(older, line())
        result = try await run(["status"], backend())
        #expect(hosts(result.object).first(where: { $0["source"] as? String == "self" })?["name"] as? String == "Build VM")
    }
}
