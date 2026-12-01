@testable import CmuxNextAgentPane
import Foundation
import Testing

/// A terminal opened from an agent chat (Cmd-D, Cmd-T, Cmd-N, the header's Terminal, a shell
/// block's Open in Terminal) starts in the chat's exact folder. The daemon records no folder for a
/// chat tab, so the App reads it from the pane: the folder acpmux reported for the chat's session.
@MainActor
struct AgentPaneTerminalFolderTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    private static func folder() throws -> String {
        let path = FileManager.default.temporaryDirectory.appending(path: "terminal-folder-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A page script's pick of a folder the pane may not use, with no person behind it, never
    /// moves where a terminal starts.
    @Test func aPickWithoutThePersonLeavesTheTerminalFolder() async throws {
        let opened = try Self.folder()
        let elsewhere = try Self.folder()
        let chat = AgentPaneModel(host: NoHost())
        chat.homeFolder = "/nonexistent-home-\(UUID().uuidString)"
        chat.startFolders.resolve = { proposed in AgentPaneStartFolder(kind: .seed, cwd: proposed, agentHome: nil) }
        chat.handshakeCwd = opened
        _ = await chat.respond(to: .useFolder(elsewhere, confirm: false))
        #expect(chat.terminalFolder == opened)
    }

    /// Two picks whose replies come back in the other order: the later pick stays the terminal's folder.
    @Test func aPickThatFinishesAfterALaterPickChangesNothing() async throws {
        let earlier = try Self.folder()
        let later = try Self.folder()
        let chat = AgentPaneModel(host: NoHost())
        chat.workspaceRoots = { [earlier, later] }
        let first = chat.beginPick()
        let second = chat.beginPick()
        _ = await chat.notePicked(second, Self.ok(later))
        _ = await chat.notePicked(first, Self.ok(earlier))
        #expect(chat.terminalFolder == later)
    }

    private static func ok(_ cwd: String) -> [String: Any] { AgentPaneReply.success(["status": "ok", "cwd": cwd]) }

    private static func canonical(_ path: String) -> String { AgentPanePathPolicy.canonical(path) ?? path }
}
