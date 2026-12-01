import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Send on the New Tab page with a project picked (a fresh workspace, whose own folder is `~`):
/// the page asks the host to use the folder (`workspace.useFolder`) in the same turn as the Send,
/// then starts the chat there and sends its first prompt. The pick spent the Send's only gesture to
/// make the folder a root, so the start carried none and the first prompt came back
/// `transport.gesture_required`: "Not sent. Press Retry to send it." The gesture a pick spends now
/// goes on to the chat's start and first prompt, as a start's own gesture does. A prompt needs no
/// gesture at all now (Leo, 2026-11-17, on "Not sent: it needs your own key press or click.": "go
/// remove this").
@Suite(.serialized)
@MainActor
struct AgentPaneSendPickedFolderPromptTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    final class Clock { var now: TimeInterval = 1000 }

    private func status(_ reply: [String: Any]) -> String? { (reply["value"] as? [String: Any])?["status"] as? String }

    @Test func persistedTrustKeepsDaemonBoundariesAndReadsTheOldJournal() async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("picked-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("legacy.json"), folder = base.appendingPathComponent("project").path
        let result = try await Task.detached {
            try Data(#"{"version":1,"entries":[]}"#.utf8).write(to: url)
            let journal = AgentPanePromptJournal(url: url)
            let first = journal.recordPendingTrust(daemon: "one", folder: folder)
            let second = journal.recordPendingTrust(daemon: "two", folder: folder)
            journal.clearPendingTrust(daemon: "one", folder: folder)
            let restored = AgentPanePromptJournal(url: url)
            return (first && second, restored.pendingTrustFolders(daemon: "one"), restored.pendingTrustFolders(daemon: "two"))
        }.value
        #expect(result.0)
        #expect(result.1.isEmpty)
        #expect(result.2 == [folder])
    }

}
