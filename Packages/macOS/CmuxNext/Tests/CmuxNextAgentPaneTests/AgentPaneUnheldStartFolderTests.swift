import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A parked New Tab spare (a page no tab store wired yet) still runs the hidden Cloud sessions its
/// New Tab context reads: `session/new` with `noProject` and no folder. No workspace held the page,
/// so the relay had no folder to fill and refused each with `path.no_start_folder`: dozens per
/// launch on Leo's NIGHTLY (2026-12-05 and 06), which the nightly updater counted as a broken build.
/// A project-less start from such a page now starts in the shared `no-workspace`
/// agent-home folder; a wired page keeps its workspace's own.
@Suite(.serialized)
@MainActor
struct AgentPaneUnheldStartFolderTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static func base() throws -> String {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("agent-home-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return try #require(AcpmuxPathPolicy.canonical(folder))
    }

    static func projectlessStart() throws -> String {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": 3, "method": "session/new",
                                     "params": ["mcpServers": [Any](), "_meta": ["acpmux": ["harness": "claude", "noProject": true]]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    /// The spare's case: no store wired the page, so it gets the shared folder, and its project-less
    /// start is accepted there (made now), never refused, never the home folder.
    @Test func aProjectlessStartFromAPageNoWorkspaceHoldsIsAccepted() throws {
        let base = try Self.base()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let home = AgentHome(base: base)
        let spare = AgentPaneModel(host: NoHost())
        let fill = try #require(spare.startAgentHome(standard: home))
        #expect(fill == AgentHomeFill(home: home, workspace: AgentHomeFill.unheldID))
        let scope = AcpmuxPathPolicy.Scope(roots: [], fillCwd: nil, agentHome: fill, home: NSHomeDirectory())
        guard case .success(let checked) = AcpmuxPathPolicy.checkNow(try Self.projectlessStart(), scope: scope) else {
            Issue.record("a project-less start from a page no workspace holds was refused")
            return
        }
        let params = try #require(((try? JSONSerialization.jsonObject(with: Data(checked.text.utf8))) as? [String: Any])?["params"] as? [String: Any])
        let cwd = try #require(params["cwd"] as? String)
        #expect(cwd == base + "/" + AgentHomeFill.unheldID)
        #expect(AcpmuxPathPolicy.isDirectory(cwd))
    }

    /// Before: the same start with no agent-home fill is refused, naming the missing folder.
    @Test func withoutTheFillTheStartIsRefused() throws {
        let scope = AcpmuxPathPolicy.Scope(roots: [], fillCwd: nil, agentHome: nil, home: NSHomeDirectory())
        guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try Self.projectlessStart(), scope: scope) else {
            Issue.record("a start with no folder to fill was accepted")
            return
        }
        #expect(refusal.error == .pathInvalid)
    }

    /// A page a tab store wired keeps its workspace's folder, and while no workspace holds it, no
    /// fill (refused as before): only an unwired page gets the shared folder.
    @Test func aWiredPageKeepsItsWorkspacesFolder() throws {
        let home = AgentHome(base: "/nonexistent-agent-home")
        let chat = AgentPaneModel(host: NoHost())
        chat.workspaceAgentHome = { AgentHomeFill(home: home, workspace: "w") }
        #expect(chat.startAgentHome(standard: home) == AgentHomeFill(home: home, workspace: "w"))
        chat.workspaceAgentHome = { nil }
        #expect(chat.startAgentHome(standard: home) == nil)
    }
}
