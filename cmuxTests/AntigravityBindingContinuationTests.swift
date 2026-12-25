import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The binding-supersession continuation record (#69923): when a live
/// surface.resume binding supersedes the restore-time agent snapshot, the
/// record handed to the CLI must carry the binding's hook-observed Antigravity
/// model so the resumed conversation re-applies it as `--model`.
@MainActor
@Suite("Antigravity resume binding continuation")
struct AntigravityBindingContinuationTests {
    @Test("A superseding antigravity binding keeps its observed model in the continuation record")
    func supersedingBindingKeepsObservedModel() throws {
        let sessionID = "antigravity-binding-session"
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        defer { tabManager.tabs.forEach { $0.teardownAllPanels() } }
        // The restore-time snapshot names a different (Claude) session, so the
        // live antigravity binding supersedes it — the exact path a hook wins
        // after publishing a fresh binding post-restore.
        let workspace = tabManager.addWorkspace(
            workingDirectory: "/tmp",
            initialTerminalInput: nil,
            initialTerminalStartupRestoreAgent: SessionRestorableAgentSnapshot(
                kind: .claude,
                sessionId: "claude-other-session",
                workingDirectory: "/tmp"
            ),
            autoWelcomeIfNeeded: false
        )
        let panelID = try #require(workspace.focusedPanelId)
        let binding = supersedingAntigravityBinding(sessionID: sessionID)
        workspace.surfaceResumeBindingsByPanelId[panelID] = binding
        let target = ControlSurfaceResumeTarget.workspace(
            tabManager: tabManager,
            workspace: workspace,
            surfaceID: panelID
        )

        let record = try #require(TerminalController.shared.controlSurfaceRestoreRecord(
            target: target,
            binding: binding
        ))

        #expect(record.kind == "antigravity")
        #expect(record.checkpointID == sessionID)
        #expect(
            record.modelName == "Gemini 4 Neon",
            "The continuation record must keep the binding's observed model"
        )
        #expect(
            record.preparedArguments?.contains("--model") == true,
            "The prepared resume argv must re-apply the model, saw \(String(describing: record.preparedArguments))"
        )
        #expect(record.preparedArguments?.contains("Gemini 4 Neon") == true)
    }

    private func supersedingAntigravityBinding(sessionID: String) -> SurfaceResumeBindingSnapshot {
        SurfaceResumeBindingSnapshot(
            name: "Antigravity",
            kind: "antigravity",
            command: "agy '--conversation' '\(sessionID)'",
            cwd: "/tmp",
            checkpointId: sessionID,
            source: "agent-hook",
            launchCommand: AgentLaunchCommandSnapshot(
                executablePath: "agy",
                arguments: ["agy"],
                workingDirectory: "/tmp",
                source: "agent-hook"
            ),
            modelName: "Gemini 4 Neon",
            autoResume: true,
            updatedAt: 1_800_000_000
        )
    }
}
