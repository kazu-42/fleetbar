@testable import FleetBarAgentKit
import Foundation
import Testing

@Suite struct AgentProtocolTests {
    @Test func aRequestReadsBackAsWritten() throws {
        let request = AgentRequest(id: 42, detail: true, probes: [.sensors, .processes, .disk])
        #expect(request.line == "round 42 detail=1 probes=procs,disk,sensors")
        #expect(try AgentRequest.parse(Array(request.line.utf8)) == request)
        let closed = AgentRequest(id: 1, detail: false, probes: [])
        #expect(closed.line == "round 1 detail=0 probes=-")
        #expect(try AgentRequest.parse(Array(closed.line.utf8)) == closed)
        let every = AgentRequest(id: AgentRequest.maximumID, detail: false, probes: Set(AgentRequest.Probe.allCases))
        #expect(try AgentRequest.parse(Array(every.line.utf8)) == every)
    }

    /// Only the exact form is a request: the agent never guesses at a line.
    @Test(arguments: [
        ("", "expected 4 tokens, got 1"),
        ("round", "expected 4 tokens, got 1"),
        ("round 1 detail=0", "expected 4 tokens, got 3"),
        ("round 1 detail=0 probes=- extra", "expected 4 tokens, got 5"),
        ("round  1 detail=0 probes=-", "expected 4 tokens, got 5"),
        ("round 1 detail=0 probes=- ", "expected 4 tokens, got 5"),
        ("ROUND 1 detail=0 probes=-", "unknown request"),
        ("exec 1 detail=0 probes=-", "unknown request"),
        ("round -1 detail=0 probes=-", "bad id"),
        ("round 01 detail=0 probes=-", "bad id"),
        ("round 1234567890 detail=0 probes=-", "bad id"),
        ("round 1e3 detail=0 probes=-", "bad id"),
        ("round x detail=0 probes=-", "bad id"),
        ("round 1 detail=2 probes=-", "bad detail flag"),
        ("round 1 detail=true probes=-", "bad detail flag"),
        ("round 1 detail=0 probe=-", "bad probes"),
        ("round 1 detail=0 probes=", "unknown probe"),
        ("round 1 detail=0 probes=procs,", "unknown probe"),
        ("round 1 detail=0 probes=procs,procs", "probe listed twice"),
        ("round 1 detail=0 probes=$(reboot)", "unknown probe"),
        ("round 1 detail=0 probes=procs;rm", "unknown probe"),
        ("round 1 detail=0 probes=-,procs", "unknown probe"),
    ])
    func malformedRequestsAreRefused(line: String, reason: String) {
        #expect(throws: AgentProtocolError.malformed(reason)) {
            try AgentRequest.parse(Array(line.utf8))
        }
    }

    @Test func controlCharactersAndNonASCIIAreRefused() {
        for line in ["round 1\tdetail=0 probes=-", "round 1 detail=0 probes=-\r", "round 1 détail=0 probes=-", "round 1 detail=0 probes=-\u{0}"] {
            #expect(throws: AgentProtocolError.notASCII) {
                try AgentRequest.parse(Array(line.utf8))
            }
        }
        let long = "round 1 detail=0 probes=" + String(repeating: "procs,", count: 30)
        #expect(throws: AgentProtocolError.tooLong) {
            try AgentRequest.parse(Array(long.utf8))
        }
    }

    @Test func helloAndRepliesAreOneLineOfJSON() throws {
        let hello = AgentHello(kernel: "Linux", arch: "x86_64")
        let line = AgentLines.encode(hello)
        #expect(!line.contains("\n"))
        #expect(try AgentLines.decode(AgentHello.self, from: line) == hello)
        #expect(hello.isCurrent)
        var old = hello
        old.version = "0.9.0"
        #expect(!old.isCurrent)

        let round = AgentRound(
            hostname: "build\nhost",
            release: "Ubuntu 24.04 LTS",
            kernel: "Linux",
            uptime: 12,
            cpu: 3.5,
            memory: .init(used: 1, total: 2, swapUsed: 0, swapTotal: 0),
            processes: .init(byCPU: [.init(pid: 7, name: "node", args: "node /srv/a b", user: "deploy", cpu: 12.5)], byMemory: [], allUsers: true)
        )
        let reply = AgentReply(id: 9, round: round)
        let text = AgentLines.encode(reply)
        #expect(!text.contains("\n"))
        #expect(try AgentLines.decode(AgentReply.self, from: text) == reply)
        #expect(try AgentLines.decode(AgentReply.self, from: AgentSession.refusal(.tooLong)).error == AgentProtocolError.tooLong.message)
    }
}

@Suite struct LineSplitterTests {
    @Test func linesArriveWholeWhateverTheChunks() {
        var splitter = LineSplitter()
        #expect(splitter.feed(Array("round 1 de".utf8)).isEmpty)
        let lines = splitter.feed(Array("tail=0 probes=-\nround 2 detail=0 probes=-\nround".utf8))
        #expect(lines.map { try? $0.get() } == [Array("round 1 detail=0 probes=-".utf8), Array("round 2 detail=0 probes=-".utf8)])
        // Input that ends without a newline is no request.
        #expect(splitter.feed([]).isEmpty)
    }

    @Test func anOverlongLineIsRefusedOnceAndDropped() {
        var splitter = LineSplitter()
        let long = [UInt8](repeating: UInt8(ascii: "a"), count: AgentProtocol.maximumRequestLength * 3)
        let first = splitter.feed(long)
        #expect(first.count == 1)
        #expect(first.first.map { if case .failure(.tooLong) = $0 { true } else { false } } == true)
        // The rest of it, up to its newline, is dropped; the next line reads.
        let next = splitter.feed(Array("aaaa\nround 3 detail=0 probes=-\n".utf8))
        #expect(next.map { try? $0.get() } == [Array("round 3 detail=0 probes=-".utf8)])
    }
}

/// A source that records what it was asked and answers with a fixed round.
private final class RecordingSource: AgentRoundSource {
    var requests: [AgentRequest] = []
    var answers = true

    func round(_ request: AgentRequest) async -> AgentRound? {
        requests.append(request)
        guard answers else { return nil }
        return AgentRound(hostname: "h", release: "r", kernel: "Linux", uptime: 1, memory: .init(used: 1, total: 2, swapUsed: 0, swapTotal: 0))
    }
}

@Suite struct AgentSessionTests {
    @Test func aRequestIsAnsweredWithItsID() async throws {
        let source = RecordingSource()
        let session = AgentSession(source: source)
        let reply = try AgentLines.decode(AgentReply.self, from: #require(await session.reply(to: Array("round 5 detail=1 probes=procs".utf8))))
        #expect(reply.id == 5)
        #expect(reply.round?.hostname == "h")
        #expect(source.requests == [AgentRequest(id: 5, detail: true, probes: [.processes])])
    }

    @Test func aBadLineReadsNothing() async throws {
        let source = RecordingSource()
        let session = AgentSession(source: source)
        let reply = try AgentLines.decode(AgentReply.self, from: #require(await session.reply(to: Array("sh -c 'rm -rf ~'".utf8))))
        #expect(reply.id == nil)
        #expect(reply.round == nil)
        #expect(reply.error != nil)
        #expect(source.requests.isEmpty)
    }

    @Test func aFailedReadSaysSoForItsRound() async throws {
        let source = RecordingSource()
        source.answers = false
        let reply = try AgentLines.decode(AgentReply.self, from: #require(await AgentSession(source: source).reply(to: Array("round 8 detail=0 probes=-".utf8))))
        #expect(reply.id == 8)
        #expect(reply.round == nil)
        #expect(reply.error == "could not read the host's statistics")
    }
}

@Suite struct ProcessNamesTests {
    @Test(arguments: [
        ("[kworker/0:1]", nil as String?, "kworker/0:1"),
        ("/usr/bin/node /srv/app/server.js --port 80", nil, "node"),
        ("-bash", nil, "bash"),
        ("sshd: deploy@notty", nil, "sshd"),
        ("/Applications/Visual Studio Code.app/Contents/MacOS/Electron --type=renderer", nil, "Electron"),
        ("", "/usr/sbin/cron", "cron"),
        (nil, nil, "?"),
    ])
    func namesComeFromTheCommandLine(line: String?, comm: String?, name: String) {
        #expect(ProcessNames.display(commandLine: line, comm: comm) == name)
    }
}
