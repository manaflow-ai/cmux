@testable import CmuxNextAgentPane
import Foundation
import Testing

/// New Worktree (cx-lyqio.2): a new chat's page asks for a worktree of its folder, and the App
/// runs the session host's `git.worktree.create` there. It needs a real click in the pane, a chat
/// whose repository is this Mac's, and a folder a chat may start in (the check a picked folder gets).
/// Apply (cx-lyqio.4) runs `git.worktree.apply` in the chat's own worktree, on a click, and Remove
/// (cx-lyqio.5) runs `git.worktree.remove` there the same way.
@MainActor
struct AgentPaneGitWorktreeTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// The writes the App was asked to run, with the folder each runs in.
    @MainActor
    private final class Sent {
        var calls: [(AgentPaneGitWrite, String)] = []
    }

    /// A real project folder, as a chat's folder is: the check a picked folder gets resolves it.
    private static func rig() throws -> (AgentPaneModel, Sent, String) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "git-worktree-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let model = AgentPaneModel(host: NoHost())
        model.workspaceRoots = { [folder] }
        model.gitWritesHere = { true }
        let sent = Sent()
        model.onGitWrite = { write, cwd in
            sent.calls.append((write, cwd))
            return Data(#"{"value":{"root":"/Users/me/.cmux/worktrees/app/fix-login","branch":"cmux/fix-login"},"replayed":false}"#.utf8)
        }
        return (model, sent, folder)
    }

    private static func request(_ params: [String: Any]) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": "git.worktree.create", "params": params])
    }

    /// Page script alone makes no worktree.
    @Test func withoutAClickNothingRuns() async throws {
        let (model, sent, folder) = try Self.rig()
        let reply = await model.respond(to: Self.request(["cwd": folder, "idempotency_key": "k1"]))
        #expect(reply["ok"] as? Bool == false)
        #expect(sent.calls.isEmpty)
    }

    /// The chat's session lives in a worktree of this Mac.
    private actor WorktreeHost: AgentPaneHostProviding {
        let folder: AgentPaneSessionFolder
        init(_ folder: AgentPaneSessionFolder) { self.folder = folder }
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
        func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? { sessionId == "s1" ? folder : nil }
    }

    private static let worktreeRoot = "/Users/me/.cmux/worktrees/app/fix-login"

    private static func applyRig(isLocal: Bool = true) -> (AgentPaneModel, Sent) {
        let model = AgentPaneModel(host: WorktreeHost(AgentPaneSessionFolder(cwd: worktreeRoot, isLocal: isLocal)), sessionId: "s1")
        model.gitWritesHere = { true }
        let sent = Sent()
        model.onGitWrite = { write, cwd in
            sent.calls.append((write, cwd))
            return Data(#"{"value":{"main_root":"/Users/me/app","files":["a.txt"]},"replayed":false}"#.utf8)
        }
        return (model, sent)
    }

    private static func apply(_ params: [String: Any]) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": "git.worktree.apply", "params": params])
    }

    private static func remove(_ params: [String: Any]) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": "git.worktree.remove", "params": params])
    }

}
