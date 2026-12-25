import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Customize chat at launch was refused with "path.agent_home_unmade" and nothing else
/// (feature-flows walk 46310643925, a throwaway home under /private/tmp), so nobody could tell
/// which of AgentHome.ensure's rules refused it. `made(_:)` names the rule and the path it broke at,
/// and the start refusal carries it as its detail.
@Suite(.serialized)
@MainActor
struct AgentHomeUnmadeWhyTests {
    /// A walk-shaped home: a new folder under /tmp, resolved, with the skeleton
    /// `walk_home.py` makes (`Library/Application Support`), and nothing of cmux's yet.
    static func walkHome() throws -> String {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cmux-walk-home.\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: home + "/Library/Application Support", withIntermediateDirectories: true)
        return try #require(AcpmuxPathPolicy.canonical(home))
    }

    @Test func aFreshWalkHomeMakesTheFolder() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agentHome = AgentHome(base: home + "/Library/Application Support/cmux-next/agent-home")
        let made = try agentHome.made("home").get()
        #expect(made == agentHome.base + "/home")
        #expect(agentHome.ensure("home") == made)
    }

    /// A DEV build and a launch under a state root keep their agent-home in `cmux-next/builds/<key>`
    /// (`BuildStatePaths.ownRoot`). On a fresh home nothing has made `builds` yet, and the first
    /// message was refused with "That folder no longer exists".
    @Test func aFreshBuildWithItsOwnStateMakesTheFolder() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agentHome = AgentHome(base: home + "/Library/Application Support/cmux-next/builds/some.build/agent-home")
        #expect(try agentHome.made("home").get() == agentHome.base + "/home")
    }

    /// Only cmux's own folders are made: `builds/<key>` of anything else is still named and refused.
    @Test func aBuildsFolderOutsideCmuxNextIsNotMade() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agentHome = AgentHome(base: home + "/Library/Gone/builds/some.build/agent-home")
        guard case .failure(let unmade) = agentHome.made("home") else { Issue.record("made a folder above the base"); return }
        #expect(unmade.why == home + "/Library/Gone is missing, above the folders cmux makes")
    }

    @Test func aMissingFolderAboveTheBaseIsNamed() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agentHome = AgentHome(base: home + "/Library/Gone/cmux-next/agent-home")
        guard case .failure(let unmade) = agentHome.made("home") else { Issue.record("made a folder above the base"); return }
        #expect(unmade.why == home + "/Library/Gone is missing, above the folders cmux makes")
    }

    @Test func aSymlinkInThePathIsNamed() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/Library/Application Support/cmux-next", withDestinationPath: home + "/real")
        let agentHome = AgentHome(base: home + "/Library/Application Support/cmux-next/agent-home")
        guard case .failure(let unmade) = agentHome.made("home") else { Issue.record("followed a symlink"); return }
        #expect(unmade.why == home + "/Library/Application Support/cmux-next is a symlink")
        #expect(agentHome.ensure("home") == nil)
    }

    @Test func anUnsafeWorkspaceIDIsNamed() throws {
        let agentHome = AgentHome(base: "/nowhere/agent-home")
        guard case .failure(let unmade) = agentHome.made("../up") else { Issue.record("made an unsafe id"); return }
        #expect(unmade.why == "workspace id \"../up\" names no safe folder")
    }

    /// The start refusal carries the rule as its detail, so `chat.composer.get`'s start_refused
    /// and the page read it after the code and reason.
    @Test func theStartRefusalCarriesTheRule() throws {
        let home = try Self.walkHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agentHome = AgentHome(base: home + "/Library/Gone/cmux-next/agent-home")
        let frame = try AgentPaneStaleStartFolderTests.frame(["mcpServers": [Any]()])
        let scope = AcpmuxPathPolicy.Scope(roots: [], fillCwd: nil, agentHome: AgentHomeFill(home: agentHome, workspace: "home"))
        guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(frame, scope: scope) else { Issue.record("started"); return }
        #expect(refusal.reason == AcpmuxPathPolicy.agentHomeUnmadeReason)
        #expect(refusal.detail == "agent-home not made: " + home + "/Library/Gone is missing, above the folders cmux makes")
    }
}
