import Darwin
@testable import FleetBarCore
import Foundation
import os
import Testing

/// The snapshot socket end to end, at a path of its own in a directory of
/// its own.
@Suite(.serialized) struct SnapshotSocketTests {
    /// A short directory (a socket path holds 103 bytes) removed at the end.
    private static func directory() -> String {
        let directory = "/tmp/fbsock-\(getpid())-\(UInt32.random(in: 0 ... .max))"
        return directory
    }

    private static func remove(_ directory: String) {
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// A server that answers every request with what it was asked, and
    /// counts them.
    private static func echoServer(at path: String, seen: OSAllocatedUnfairLock<[SnapshotRequest]>) -> SnapshotServer {
        SnapshotServer(path: path) { request in
            seen.withLock { $0.append(request) }
            return (try? JSONEncoder().encode(request)) ?? Data()
        }
    }

    @Test func aRequestGetsItsAnswerOnALine() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        let path = directory + "/fleetbar.sock"
        let seen = OSAllocatedUnfairLock<[SnapshotRequest]>(initialState: [])
        let server = Self.echoServer(at: path, seen: seen)
        try server.start()
        defer { server.stop() }

        let request = SnapshotRequest(request: .refresh, hosts: ["Build VM"], processes: true, maxAge: 30, timeout: 5)
        let response = try SnapshotClient.send(request, to: path, timeout: 2).get()
        #expect(try JSONDecoder().decode(SnapshotRequest.self, from: response) == request)
        #expect(seen.withLock { $0 } == [request])
        // Many in a row, each on its own connection.
        for _ in 0 ..< 20 {
            _ = try SnapshotClient.send(SnapshotRequest(request: .snapshot), to: path, timeout: 2).get()
        }
        #expect(seen.withLock { $0.count } == 21)
    }

    @Test func onlyItsOwnerCanReachIt() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        let path = directory + "/fleetbar.sock"
        let server = Self.echoServer(at: path, seen: .init(initialState: []))
        try server.start()
        defer { server.stop() }
        var status = stat()
        #expect(stat(directory, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o700)
        #expect(lstat(path, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFSOCK)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(status.st_uid == getuid())
    }

    @Test func badRequestsGetAnErrorAndNothingIsAsked() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        let path = directory + "/fleetbar.sock"
        let seen = OSAllocatedUnfairLock<[SnapshotRequest]>(initialState: [])
        let server = Self.echoServer(at: path, seen: seen)
        try server.start()
        defer { server.stop() }

        func send(_ line: String) throws -> SnapshotFailure {
            let response = try Self.raw(line, to: path)
            return try FleetSnapshot.decoder.decode(SnapshotFailure.self, from: response)
        }
        #expect(try send("not json\n").error == SnapshotRequestError.malformed.message)
        #expect(try send(#"{"request":"reboot","schemaVersion":1}"# + "\n").error == SnapshotRequestError.malformed.message)
        #expect(try send(#"{"request":"snapshot","schemaVersion":2}"# + "\n").error == SnapshotRequestError.unsupportedVersion(2).message)
        #expect(try send(#"{"request":"snapshot","schemaVersion":1,"maxAge":-1}"# + "\n").error == SnapshotRequestError.badMaxAge.message)
        #expect(try send(#"{"request":"refresh","schemaVersion":1,"timeout":600}"# + "\n").error == SnapshotRequestError.badTimeout.message)
        #expect(try send(#"{"request":"snapshot","schemaVersion":1,"hosts":[""]}"# + "\n").error == SnapshotRequestError.badHosts.message)
        #expect(try send(String(repeating: "x", count: 5000)).error == SnapshotRequestError.tooLong.message)
        #expect(seen.withLock { $0 }.isEmpty)
    }

    @Test func aClientThatSendsNothingIsClosedWithAnError() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        let path = directory + "/fleetbar.sock"
        let server = Self.echoServer(at: path, seen: .init(initialState: []))
        try server.start()
        defer { server.stop() }
        let started = Date()
        let response = try Self.raw(nil, to: path, timeout: 5)
        #expect(Date().timeIntervalSince(started) < 4)
        #expect(try FleetSnapshot.decoder.decode(SnapshotFailure.self, from: response).error.hasPrefix("no request within"))
    }

    @Test func aStaleSocketIsReplacedButALiveOneIsNotTakenOver() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        let path = directory + "/fleetbar.sock"
        let first = Self.echoServer(at: path, seen: .init(initialState: []))
        try first.start()
        // Another FleetBar would find this one answering.
        let second = Self.echoServer(at: path, seen: .init(initialState: []))
        #expect(throws: SnapshotServerError.inUse) { try second.start() }
        first.stop()
        #expect(!FileManager.default.fileExists(atPath: path))

        // A socket left by a FleetBar that crashed: nobody listens on it.
        let orphan = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try #require(SnapshotSocket.address(path))
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(orphan, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0)
        close(orphan)
        #expect(SnapshotClient.send(SnapshotRequest(request: .snapshot), to: path, timeout: 1) == .failure(.notRunning))
        let third = Self.echoServer(at: path, seen: .init(initialState: []))
        try third.start()
        defer { third.stop() }
        _ = try SnapshotClient.send(SnapshotRequest(request: .snapshot), to: path, timeout: 2).get()
    }

    @Test func aFileThatIsNotASocketIsLeftAlone() throws {
        let directory = Self.directory()
        defer { Self.remove(directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = directory + "/fleetbar.sock"
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: path))
        let server = Self.echoServer(at: path, seen: .init(initialState: []))
        #expect(throws: SnapshotServerError.pathTaken(path)) { try server.start() }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep me")
    }

    @Test func withoutAServerTheClientSaysTheAppIsNotRunning() {
        #expect(SnapshotClient.send(SnapshotRequest(request: .snapshot), to: "/tmp/fbsock-none-\(getpid())/fleetbar.sock", timeout: 1) == .failure(.notRunning))
    }

    /// Writes `line` (or nothing) and reads the answer up to its newline.
    private static func raw(_ line: String?, to path: String, timeout: Double = 2) throws -> Data {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        let address = try #require(SnapshotSocket.address(path))
        SnapshotSocket.setTimeout(descriptor, timeout)
        #expect(SnapshotSocket.connect(descriptor, to: address) == 0)
        if let line { _ = SnapshotSocket.writeAll(descriptor, Data(line.utf8)) }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            response.append(contentsOf: chunk[0 ..< count])
        }
        return response.split(separator: UInt8(ascii: "\n")).first.map { Data($0) } ?? Data()
    }
}

/// `fleetbar status` and `pick` against a made-up app or none.
@Suite(.serialized) struct FleetCLITests {
    private static let hosts = [SnapshotFixtures.mac, SnapshotFixtures.linux, SnapshotFixtures.studio, SnapshotFixtures.down]

    private static func context(socket path: String, oneshots: OSAllocatedUnfairLock<Int>) -> FleetCLI.Context {
        FleetCLI.Context(socketPath: path, hosts: { hosts }) { chosen, processes, maxAge in
            oneshots.withLock { $0 += 1 }
            var snapshot = SnapshotFixtures.snapshot(processes: processes, maxAge: maxAge)
            snapshot.appRunning = false
            snapshot.hosts = snapshot.hosts.filter { host in chosen.contains { $0.name == host.name } }
            for index in snapshot.hosts.indices { snapshot.hosts[index].source = .oneshot }
            return snapshot
        }
    }

    @Test func withoutTheAppTheCLISamplesOnceAndSaysSo() async throws {
        let oneshots = OSAllocatedUnfairLock(initialState: 0)
        let context = Self.context(socket: "/tmp/fbsock-none-\(getpid())/fleetbar.sock", oneshots: oneshots)
        let output = await FleetCLI.status(StatusOptions(json: true), context: context)
        #expect(output.status == 0)
        #expect(oneshots.withLock { $0 } == 1)
        #expect(output.stderr.contains("not running"))
        let snapshot = try FleetSnapshot.decoder.decode(FleetSnapshot.self, from: Data(output.stdout.utf8))
        #expect(!snapshot.appRunning)
        #expect(snapshot.hosts.allSatisfy { $0.source == .oneshot })
        #expect(snapshot.hosts.count == 4)
    }

    @Test func withTheAppTheCLIReadsItsSnapshot() async throws {
        let directory = "/tmp/fbsock-\(getpid())-cli"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/fleetbar.sock"
        let requests = OSAllocatedUnfairLock<[SnapshotRequest]>(initialState: [])
        let server = SnapshotServer(path: path) { request in
            requests.withLock { $0.append(request) }
            return try! FleetSnapshot.encoder(pretty: false).encode(SnapshotFixtures.snapshot(processes: request.processes ?? false, maxAge: request.maxAge ?? 120))
        }
        try server.start()
        defer { server.stop() }
        let oneshots = OSAllocatedUnfairLock(initialState: 0)
        let context = Self.context(socket: path, oneshots: oneshots)

        var output = await FleetCLI.status(StatusOptions(), context: context)
        #expect(output.status == 0)
        #expect(output.stderr.isEmpty)
        #expect(output.stdout.hasPrefix("HOST"))
        #expect(output.stdout.contains("Build VM") && output.stdout.contains("busy") && output.stdout.contains("unreachable"))
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .snapshot, maxAge: 120))

        // --refresh asks the app to sample now; --procs asks for processes,
        // which the app reads in a round when it has none.
        _ = await FleetCLI.status(StatusOptions(hosts: ["Build VM"], refresh: true), context: context)
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .refresh, hosts: ["Build VM"], maxAge: 0, timeout: SnapshotRequest.defaultTimeout))
        output = await FleetCLI.status(StatusOptions(processes: true), context: context)
        #expect(requests.withLock { $0.last } == SnapshotRequest(request: .refresh, processes: true, maxAge: 120, timeout: SnapshotRequest.defaultTimeout))
        #expect(output.stdout.contains("swift-frontend"))

        // The pick and its exit status.
        output = await FleetCLI.pick(PickOptions(requirements: PlacementRequirements(cores: 4)), context: context)
        #expect(output.status == 0)
        #expect(output.stdout.hasPrefix("pick: Build VM (ssh build-vm)"))
        output = await FleetCLI.pick(PickOptions(json: true, requirements: PlacementRequirements(cores: 64)), context: context)
        #expect(output.status == FleetCLI.exitNoFit)
        let placement = try FleetSnapshot.decoder.decode(PlacementResult.self, from: Data(output.stdout.utf8))
        #expect(placement.pick == nil)
        #expect(oneshots.withLock { $0 } == 0)
    }

    @Test func aStaleSnapshotIsJudgedByTheCallersMaxAge() async throws {
        let oneshots = OSAllocatedUnfairLock(initialState: 0)
        let context = Self.context(socket: "/tmp/fbsock-none-\(getpid())/fleetbar.sock", oneshots: oneshots)
        let output = await FleetCLI.status(StatusOptions(json: true, maxAge: 4), context: context)
        let snapshot = try FleetSnapshot.decoder.decode(FleetSnapshot.self, from: Data(output.stdout.utf8))
        #expect(snapshot.maxAgeSeconds == 4)
        #expect(snapshot.hosts.map(\.stale) == [true, true, false, true])
    }

    @Test func unknownHostsAreUsageErrors() async {
        let context = Self.context(socket: "/tmp/fbsock-none-\(getpid())/fleetbar.sock", oneshots: .init(initialState: 0))
        var output = await FleetCLI.status(StatusOptions(hosts: ["Nowhere"]), context: context)
        #expect(output.status == FleetCLI.exitUsage)
        #expect(output.stderr.contains("no host named \"Nowhere\""))
        output = await FleetCLI.pick(PickOptions(requirements: PlacementRequirements(only: ["Build VM", "Gone"])), context: context)
        #expect(output.status == FleetCLI.exitUsage)
        // An ssh destination names a host too.
        output = await FleetCLI.status(StatusOptions(hosts: ["build-vm"]), context: context)
        #expect(output.status == 0)
    }

    @Test func anAppThatRefusesTheRequestIsAnError() async throws {
        let directory = "/tmp/fbsock-\(getpid())-refuse"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/fleetbar.sock"
        let server = SnapshotServer(path: path) { _ in SnapshotFailure(error: "FleetBar is quitting").line.dropLast() }
        try server.start()
        defer { server.stop() }
        let output = await FleetCLI.status(StatusOptions(), context: Self.context(socket: path, oneshots: .init(initialState: 0)))
        #expect(output.status == 1)
        #expect(output.stderr.contains("FleetBar is quitting"))
    }
}
