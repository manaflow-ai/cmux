import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A walk's HOME is `/tmp/cmux-walk-home.*`, `/private/tmp/...` on disk (feature-flows agent-chat and
/// customize-composer, 2026-11-29: "start refused: transport.path_invalid"). The agent-home base kept
/// the `/tmp` spelling, so `ensure` met the `/tmp` symlink and gave no folder for any new chat in a
/// folderless workspace. The account's own prefix is resolved; a symlink cmux did not get from the
/// account still gives no folder.
@Suite struct AgentHomeLinkedHomeTests {
    static func linkedHome() throws -> (link: String, real: String) {
        let real = try #require(AcpmuxPathPolicy.canonical(FileManager.default.temporaryDirectory.path))
            + "/agent-home-linked-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        let link = real + "-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        return (link, real)
    }

    @Test func aBaseUnderALinkedHomeMakesTheFolder() throws {
        let home = try Self.linkedHome()
        // An account's home has its Library/Application Support; cmux makes only the folders from
        // `cmux-next` down (``AgentHome/privateFoldersRefusal(_:from:)``, since b3f6b60c), so a bare
        // linked folder gave nil here for a reason this test is not about (#68006 came red with it).
        try FileManager.default.createDirectory(atPath: home.real + "/Library/Application Support",
                                                withIntermediateDirectories: true)
        let base = home.link + "/Library/Application Support/cmux-next/agent-home"
        #expect(AgentHome(base: base).ensure("home") == nil, "the unresolved base meets the link")
        let anchored = AgentHome.anchored(base, anchors: [home.link])
        #expect(anchored == home.real + "/Library/Application Support/cmux-next/agent-home")
        let folder = AgentHome(base: anchored).ensure("home")
        #expect(folder == anchored + "/home")
    }

    @Test func aLinkUnderTheAnchorStillGivesNoFolder() throws {
        let home = try Self.linkedHome()
        let elsewhere = try Self.linkedHome()
        try FileManager.default.createDirectory(atPath: home.real + "/Library", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.real + "/Library/Application Support",
                                                   withDestinationPath: elsewhere.real)
        let anchored = AgentHome.anchored(home.link + "/Library/Application Support/cmux-next/agent-home",
                                          anchors: [home.link])
        #expect(AgentHome(base: anchored).ensure("home") == nil)
    }

    @Test func aBaseOutsideEveryAnchorIsKept() {
        #expect(AgentHome.anchored("/nowhere/agent-home", anchors: ["/tmp"]) == "/nowhere/agent-home")
        #expect(AgentHome.anchored("/tmpfoo/agent-home", anchors: ["/tmp"]) == "/tmpfoo/agent-home")
    }
}
