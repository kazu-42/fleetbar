import CryptoKit
@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import os
import Testing

/// A server's home as the companion installer sees it through its shell:
/// files and links by path under $HOME, and the scripts that touch them.
final class FakeHome: AgentRemote, @unchecked Sendable {
    /// The install's token for its temporary names.
    static let token = "0a1b2c3d"

    struct State {
        var files: [String: Data] = [:]
        var links: [String: String] = [:]
        var scripts: [String] = []
        /// Uploads arrive corrupted.
        var corrupt = false
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let skills: SkillBundle

    init(skills: SkillBundle) {
        self.skills = skills
    }

    var destinations: [(path: String, file: SkillBundle.File)] {
        ServerPaths.skillFolders.flatMap { folder in skills.files.map { ("\(folder)/\($0.path)", $0) } }
    }

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func run(_ script: String, input: URL?) async -> ProcessResult {
        let destinations = destinations
        return state.withLock { state in
            state.scripts.append(script)
            if script == AgentInstaller.companionCheckScript(files: destinations.map(\.path)) {
                var lines: [String] = []
                if let target = state.links[".local/bin/fleetbar"] {
                    lines.append("link \(target)")
                } else if state.files[".local/bin/fleetbar"] != nil {
                    lines.append("link-file")
                } else {
                    lines.append("link-none")
                }
                for folder in ServerPaths.skillFolders where state.links[folder] != nil {
                    lines.append("dir-link \(folder)")
                }
                for (path, _) in destinations {
                    lines.append(state.files[path].map { "file \(Self.sha($0)) \(path)" } ?? "file - \(path)")
                }
                return ProcessResult(status: 0, output: lines.joined(separator: "\n") + "\n")
            }
            if script == AgentInstaller.linkScript {
                guard state.links[".local/bin/fleetbar"] == nil, state.files[".local/bin/fleetbar"] == nil else { return ProcessResult(status: 1, output: "") }
                state.links[".local/bin/fleetbar"] = "fleetbar-agent"
                return ProcessResult(status: 0, output: "")
            }
            for (path, file) in destinations {
                let partial = (path as NSString).deletingLastPathComponent + "/." + (path as NSString).lastPathComponent + ".partial." + Self.token
                if script == AgentInstaller.skillUploadScript(path, token: Self.token), let input, var data = try? Data(contentsOf: input) {
                    if state.corrupt { data.append(0x21) }
                    state.files[partial] = data
                    return ProcessResult(status: 0, output: "")
                }
                if script == AgentInstaller.skillActivateScript(path, sha256: file.sha256, token: Self.token) {
                    guard let data = state.files.removeValue(forKey: partial), Self.sha(data) == file.sha256 else {
                        return ProcessResult(status: 1, output: "")
                    }
                    state.files[path] = data
                    return ProcessResult(status: 0, output: "")
                }
            }
            return ProcessResult(status: 127, output: "", errorOutput: "sh: unknown script\n")
        }
    }

    func startStream() -> (any AgentChannel)? { nil }
}

/// fleetbar for a server's own agents: the CLI's link to the agent and the
/// skill in the folders they read, each file checked against this build's,
/// and nothing else touched.
@Suite struct CompanionInstallerTests {
    private static func skills() throws -> SkillBundle {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-skill-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory.appending(path: "references"), withIntermediateDirectories: true)
        try Data("---\nname: fleetbar\nmetadata:\n  version: \"2\"\n---\n# fleetbar\n".utf8).write(to: directory.appending(path: "SKILL.md"))
        try Data("# reference\n".utf8).write(to: directory.appending(path: "references/schema.md"))
        return try #require(SkillBundle.load(directory))
    }

    @Test func theBundledSkillIsReadWithItsVersionAndFiles() throws {
        let skills = try Self.skills()
        #expect(skills.version == "2")
        #expect(skills.files.map(\.path) == ["SKILL.md", "references/schema.md"])
        // The repository's own skill, which make-app.sh bundles.
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let shipped = try #require(SkillBundle.load(repository.appending(path: "skills/fleetbar")))
        #expect(shipped.files.map(\.path) == ["SKILL.md", "references/schema.md"])
    }

    @Test func aFreshHostGetsTheLinkAndTheSkillInBothFolders() async throws {
        let skills = try Self.skills()
        let home = FakeHome(skills: skills)
        let companions = await AgentInstaller.installCompanions(on: home, skills: skills, token: FakeHome.token)
        #expect(companions == AgentCompanions(cli: AgentProtocol.version, skill: "2"))
        let state = home.state.withLock { $0 }
        #expect(state.links == [".local/bin/fleetbar": "fleetbar-agent"])
        // Exactly the four files, with this build's contents, and nothing
        // left under a temporary name.
        #expect(Set(state.files.keys) == Set(home.destinations.map(\.path)))
        for (path, file) in home.destinations {
            #expect(state.files[path].map(FakeHome.sha) == file.sha256, "\(path)")
        }
        // Run again: everything is in place, so only the check runs.
        let again = await AgentInstaller.installCompanions(on: home, skills: skills, token: FakeHome.token)
        #expect(again == companions)
        #expect(home.state.withLock { $0.scripts.count } == state.scripts.count + 1)
    }

    @Test func whatIsNotFleetBarsIsLeftAlone() async throws {
        let skills = try Self.skills()
        let home = FakeHome(skills: skills)
        home.state.withLock { state in
            // Someone's own fleetbar, and a Claude skill folder linked elsewhere.
            state.files[".local/bin/fleetbar"] = Data("#!/bin/sh\n".utf8)
            state.links[".claude/skills/fleetbar"] = "/home/me/src/skills/fleetbar"
        }
        let companions = await AgentInstaller.installCompanions(on: home, skills: skills, token: FakeHome.token)
        #expect(companions.cli == nil)
        #expect(companions.problem?.contains("~/.local/bin/fleetbar") == true)
        let state = home.state.withLock { $0 }
        #expect(state.files[".local/bin/fleetbar"] == Data("#!/bin/sh\n".utf8))
        #expect(!state.files.keys.contains { $0.hasPrefix(".claude/") })
        #expect(state.files.keys.filter { $0.hasPrefix(".agents/") }.count == 2)
        #expect(!state.scripts.contains(AgentInstaller.linkScript))
    }

    @Test func aCopyThatDoesNotMatchIsNotPutInPlace() async throws {
        let skills = try Self.skills()
        let home = FakeHome(skills: skills)
        home.state.withLock { $0.corrupt = true }
        let companions = await AgentInstaller.installCompanions(on: home, skills: skills, token: FakeHome.token)
        #expect(companions.cli == AgentProtocol.version)
        #expect(companions.skill == nil)
        #expect(companions.problem != nil)
        // Neither the bad copy nor its temporary file stays.
        #expect(home.state.withLock { $0.files }.isEmpty)
    }

    @Test func aHostThatCannotBeCheckedSaysSo() async throws {
        let skills = try Self.skills()
        let broken = FakeHost()
        let companions = await AgentInstaller.installCompanions(on: broken, skills: skills, token: FakeHome.token)
        #expect(companions.cli == nil && companions.skill == nil)
        #expect(companions.problem?.hasPrefix("確認できません") == true)
    }

    @Test func theScriptsTouchOnlyTheirOwnPaths() throws {
        let skills = try Self.skills()
        let check = AgentInstaller.companionCheckScript(files: FakeHome(skills: skills).destinations.map(\.path))
        // Reads only: readlink, test and the checksums.
        for writing in ["rm ", "mv ", "ln ", "cat >", "mkdir"] {
            #expect(!check.contains(writing), "\(writing)")
        }
        let upload = AgentInstaller.skillUploadScript(".agents/skills/fleetbar/references/schema.md", token: "0a1b2c3d")
        #expect(upload == #"umask 077; mkdir -p "$HOME/.agents/skills/fleetbar/references" && cat > "$HOME/.agents/skills/fleetbar/references/.schema.md.partial.0a1b2c3d""#)
        let activate = AgentInstaller.skillActivateScript(".agents/skills/fleetbar/SKILL.md", sha256: "ab12", token: "0a1b2c3d")
        #expect(activate.contains(#"mv -f "$f" "$HOME/.agents/skills/fleetbar/SKILL.md""#))
        #expect(activate.contains(#"= "ab12""#))
        #expect(AgentInstaller.linkScript.contains("[ ! -e fleetbar ] && [ ! -L fleetbar ]"))
    }
}

/// The Mac's end of an agent's stream: an event line goes to the handler
/// as soon as it arrives; replies stay in order for the rounds.
@Suite struct AgentChannelEventTests {
    @Test func eventsReachTheHandlerAndRepliesTheirReader() async throws {
        let events = OSAllocatedUnfairLock<[AgentEvent]>(initialState: [])
        let channel = try #require(SSHAgentChannel.start("/bin/sh", arguments: ["-c", #"read line; echo '{"event":"refresh","id":7,"hosts":["Studio Mac"]}'; echo '{"id":1,"error":"x"}'; echo '{"event":"refresh","id":-1}'; cat"#]))
        channel.setEventHandler { event in events.withLock { $0.append(event) } }
        #expect(channel.send("go"))
        let line = await channel.readLine(timeout: 5)
        #expect(line == .line(#"{"id":1,"error":"x"}"#))
        for _ in 0 ..< 100 where events.withLock({ $0.isEmpty }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // The event that could not be read is dropped; neither is a reply.
        #expect(events.withLock { $0 } == [AgentEvent(id: 7, hosts: ["Studio Mac"])])
        // Lines from two threads at once never interleave.
        await withTaskGroup(of: Bool.self) { group in
            for index in 0 ..< 20 {
                group.addTask { channel.send("fleet \(String(repeating: "\(index % 10)", count: 2000))") }
            }
        }
        var echoed: [String] = []
        for _ in 0 ..< 20 {
            guard case let .line(text) = await channel.readLine(timeout: 5) else { break }
            echoed.append(text)
        }
        #expect(echoed.count == 20)
        #expect(echoed.allSatisfy { text in text.hasPrefix("fleet ") && Set(text.dropFirst(6)).count == 1 })
        _ = await channel.close()
    }
}
