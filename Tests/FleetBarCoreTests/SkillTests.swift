@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import Testing

/// skills/fleetbar, the Agent Skill that tells agents how to use the CLI:
/// within the Agent Skills limits (agentskills.io/specification), and in
/// step with the exit and error codes the CLI declares.
@Suite struct SkillTests {
    private static let skill = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "skills/fleetbar")

    @Test func theSkillIsWithinTheAgentSkillsLimits() throws {
        let text = try String(contentsOf: Self.skill.appending(path: "SKILL.md"), encoding: .utf8)
        let parts = text.components(separatedBy: "---\n")
        try #require(parts.count >= 3 && parts[0].isEmpty, "SKILL.md starts with YAML frontmatter")
        var fields: [String: String] = [:]
        for line in parts[1].split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // The name is the folder's: lowercase letters, digits and single hyphens.
        #expect(fields["name"] == Self.skill.lastPathComponent)
        #expect(fields["name"]?.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil)
        let description = try #require(fields["description"])
        #expect(!description.isEmpty && description.count <= 1024)
        #expect((fields["compatibility"]?.count ?? 0) <= 500)
        let body = parts.dropFirst(2).joined(separator: "---\n")
        #expect(body.split(separator: "\n", omittingEmptySubsequences: false).count < 500)
        // Every exit code, in the skill's table.
        for exit in FleetExit.allCases {
            #expect(body.contains("| \(exit.rawValue) | \(exit.name) |"), "\(exit.name)")
        }
    }

    @Test func theReferenceNamesEveryErrorCode() throws {
        let reference = try String(contentsOf: Self.skill.appending(path: "references/schema.md"), encoding: .utf8)
        for (code, exit) in FleetManifest.manifest.exitCodes where exit.name != FleetExit.success.name {
            #expect(reference.contains("| \(code) | \(exit.name) |"), "\(exit.name)")
            for errorCode in exit.errorCodes {
                #expect(reference.contains("`\(errorCode)`"), "\(errorCode)")
            }
        }
    }
}
