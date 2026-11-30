@testable import FleetBarAgentKit
import Foundation
import Testing

/// The fleet's snapshot on the agent's channel: what travels, its bounds,
/// and how strictly each end reads the other's lines.
@Suite struct FleetLineTests {
    static let now = Date(timeIntervalSince1970: 1_796_040_000) // 2026-12-01T12:00:00Z

    static func host(_ name: String, kind: FleetSnapshot.Kind? = .linux, age: Double = 10, freeCores: Double = 15.5) -> FleetLine.Host {
        FleetLine.Host(
            name: name,
            kind: kind,
            reachable: true,
            sampledAt: now.addingTimeInterval(-age),
            cpu: FleetSnapshot.CPU(percent: 3, idle: 97),
            cores: FleetSnapshot.Cores(logical: 16),
            load: FleetSnapshot.Load(one: 0.5, five: 0.25, fifteen: 0.13, perCore: 0.031),
            memory: FleetLine.Memory(totalBytes: 64 << 30, availableBytes: 54 << 30, swapUsedBytes: 0, swapTotalBytes: 0),
            disks: [FleetSnapshot.Disk(mount: "/", totalBytes: 200_000_000_000, freeBytes: 140_000_000_000)],
            network: FleetSnapshot.Network(rxBytesPerSecond: 12000, txBytesPerSecond: 3000),
            headroom: FleetSnapshot.Headroom(freeCores: freeCores, availableMemoryBytes: 54 << 30, busy: false)
        )
    }

    static func line(you: String = "Build VM", hosts: [FleetLine.Host]? = nil, refreshed: Int? = nil) -> FleetLine {
        FleetLine(generatedAt: now, you: you, appVersion: "0.1.0", intervalSeconds: 30, refreshed: refreshed, hosts: hosts ?? [host("This Mac", kind: .macos, age: 5), host("Build VM")])
    }

    private func payload(_ text: String) -> [UInt8] {
        Array(text.dropFirst(FleetLine.prefix.count).utf8)
    }

    @Test func aLineRoundTripsOnOneLine() throws {
        let line = Self.line(refreshed: 4)
        let text = try #require(line.text)
        #expect(text.hasPrefix("fleet {"))
        #expect(!text.contains("\n"))
        #expect(try FleetLine.parse(payload(text)) == line)
        // Three hosts' placement figures fit in a couple of kilobytes.
        let three = try #require(Self.line(hosts: [Self.host("A"), Self.host("B"), Self.host("C")]).text)
        #expect(three.utf8.count < 2500)
    }

    @Test func onlyWhatPlacementNeedsTravels() throws {
        // A snapshot's entry with everything: processes, an ssh destination,
        // the used memory, the GPU, the agent.
        var full = FleetSnapshot.Host(
            name: "This Mac", ssh: "mac", kind: .local, release: "macOS 27.0", reachable: true, consecutiveFailures: 0, source: .native,
            sampledAt: Self.now, ageSeconds: 0, stale: false,
            cpu: FleetSnapshot.CPU(percent: 31, idle: 69), cores: FleetSnapshot.Cores(logical: 12), load: FleetSnapshot.Load(one: 4.5, five: 3.75, fifteen: 3),
            memory: FleetSnapshot.Memory(totalBytes: 36 << 30, usedBytes: 20 << 30, availableBytes: 16 << 30, swapUsedBytes: 0, swapTotalBytes: 0, pressure: "normal"),
            disks: [FleetSnapshot.Disk(mount: "/System/Volumes/Data", totalBytes: 1, freeBytes: 1)], network: nil, gpu: FleetSnapshot.GPU(percent: 18),
            processes: [FleetSnapshot.Process(pid: 501, name: "swift-frontend", user: "you", cpuPercent: 96)], processScope: .user,
            headroom: FleetSnapshot.Headroom(freeCores: 7.5, availableMemoryBytes: 16 << 30, busy: false), agent: FleetSnapshot.Agent(state: "inUse", version: "1.1.0")
        )
        full.release = "macOS 27.0"
        let travelled = FleetLine.Host(full)
        let json = String(decoding: try FleetSnapshot.encoder(pretty: false).encode(travelled), as: UTF8.self)
        for absent in ["ssh", "processes", "usedBytes", "gpu", "agent", "release", "swift-frontend", "\"mac\""] {
            #expect(!json.contains(absent), "\(absent)")
        }
        // The Mac FleetBar runs on is "local" only where the CLI asks it.
        #expect(travelled.kind == .macos)
        #expect(travelled.memory?.availableBytes == 16 << 30)
    }

    @Test func aLineIsReadStrictly() throws {
        func refusal(_ line: FleetLine) -> FleetLine.ParseError? {
            let data = try! FleetSnapshot.encoder(pretty: false).encode(line)
            do {
                _ = try FleetLine.parse(Array(data))
                return nil
            } catch {
                return error
            }
        }
        var line = Self.line()
        line.v = 2
        #expect(refusal(line) == .unsupportedVersion(2))
        line = Self.line(you: "")
        #expect(refusal(line) != nil)
        line = Self.line(hosts: [Self.host("A"), Self.host("A")])
        #expect(refusal(line) == .invalid("bad or repeated host name"))
        line = Self.line(hosts: (0 ... FleetLine.maximumHosts).map { Self.host("h\($0)") })
        #expect(refusal(line) != nil)
        line = Self.line(hosts: [Self.host("A", kind: .local)])
        #expect(refusal(line) != nil)
        line = Self.line()
        line.intervalSeconds = 0
        #expect(refusal(line) != nil)
        #expect(throws: FleetLine.ParseError.malformed) { try FleetLine.parse(Array("not json".utf8)) }
        #expect(throws: FleetLine.ParseError.tooLong) { try FleetLine.parse([UInt8](repeating: 0x20, count: FleetLine.maximumLength + 1)) }
    }

    @Test func eventsAreReadStrictlyAndToldFromReplies() {
        let text = AgentLines.encode(AgentEvent(id: 3, hosts: ["Studio Mac"]))
        #expect(AgentEvent.isEvent(text))
        #expect(AgentEvent.parse(text) == AgentEvent(id: 3, hosts: ["Studio Mac"]))
        #expect(!AgentEvent.isEvent(#"{"id":3,"round":{}}"#))
        #expect(AgentEvent.parse(#"{"event":"reboot","id":1}"#) == nil)
        #expect(AgentEvent.parse(#"{"event":"refresh","id":-1}"#) == nil)
        #expect(AgentEvent.parse(#"{"event":"refresh","id":1,"hosts":[""]}"#) == nil)
        #expect(AgentEvent.parse(#"{"event":"refresh","id":1,"hosts":"#) == nil)
        #expect(AgentEvent.parse("{\"event\":\"refresh\",\"id\":1,\"pad\":\"" + String(repeating: "x", count: 5000) + "\"}") == nil)
    }

    @Test func theSplitterLetsAFleetLineThroughButNotALongRequest() throws {
        var splitter = LineSplitter()
        let fleet = try #require(Self.line().text)
        let lines = splitter.feed(Array((fleet + "\nround 1 detail=0 probes=-\n").utf8))
        #expect(lines.count == 2)
        #expect(try lines[0].get() == Array(fleet.utf8))
        #expect(try lines[1].get() == Array("round 1 detail=0 probes=-".utf8))
        // Any other line over 128 bytes, or a fleet line over its limit, is
        // refused once and dropped up to its newline.
        let long = splitter.feed(Array(("round " + String(repeating: "1", count: 200) + "\nround 2 detail=0 probes=-\n").utf8))
        #expect(long.count == 2)
        #expect(throws: AgentProtocolError.tooLong) { try long[0].get() }
        let huge = splitter.feed(Array(("fleet " + String(repeating: " ", count: FleetLine.maximumLength + 10) + "\n").utf8))
        #expect(huge.count == 1)
        #expect(throws: AgentProtocolError.tooLong) { try huge[0].get() }
    }

    @Test func aSessionTakesAFleetLineWithoutAReplyAndRefusesABadOne() async throws {
        let directory = "/tmp/fbline-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fleet = AgentFleet(socketPath: directory + "/fleetbar.sock", emit: { _ in true })
        defer { fleet.stop() }
        let session = AgentSession(source: NoSource(), fleet: fleet)
        let text = try #require(Self.line().text)
        #expect(await session.reply(to: Array(text.utf8)) == nil)
        #expect(fleet.current.line == Self.line())
        let refused = try #require(await session.reply(to: Array("fleet {\"v\":9}".utf8)))
        let reply = try AgentLines.decode(AgentReply.self, from: refused)
        #expect(reply.id == nil && reply.error == "fleet line version 9 is not 1")
        // The last good line stays.
        #expect(fleet.current.line == Self.line())
        // A stream without a fleet takes none.
        let plain = try #require(await AgentSession(source: NoSource()).reply(to: Array(text.utf8)))
        #expect(try AgentLines.decode(AgentReply.self, from: plain).error != nil)
    }

    @Test func agesComeFromTheMacsClockAndTheTimeSinceArrival() {
        var state = ServerFleetState(line: Self.line(), receivedSecondsAgo: 20)
        #expect(state.age(of: Self.host("Build VM", age: 10)) == 30)
        #expect(state.macIsReporting)
        // Three of the Mac's rounds and a margin without a line: gone quiet.
        state.receivedSecondsAgo = ServerFleetState.silenceLimit(interval: 30) + 1
        #expect(!state.macIsReporting)
        #expect(!ServerFleetState(line: nil, receivedSecondsAgo: nil).macIsReporting)
    }

    @Test func aSkillsVersionIsReadFromItsFrontmatter() {
        #expect(SkillVersion.read("---\nname: fleetbar\nmetadata:\n  version: \"2\"\n---\nbody\n") == "2")
        #expect(SkillVersion.read("---\nname: fleetbar\nmetadata:\n  author: x\n  version: 3\n---\n") == "3")
        #expect(SkillVersion.read("---\nname: fleetbar\n---\nmetadata:\n  version: \"2\"\n") == nil)
        #expect(SkillVersion.read("no frontmatter") == nil)
    }
}

/// A source that never reads anything: a fleet line needs none.
final class NoSource: AgentRoundSource {
    func round(_ request: AgentRequest) async -> AgentRound? { nil }
}
