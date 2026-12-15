import CMUXAgentLaunch
import CmuxFoundation
@testable import CmuxMobileHost
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// `sessions(workspaceID:)` serves a cached most-recent-first list; every
/// record mutation must drop that cache so readers never see stale order or
/// membership.
struct AgentChatSessionRegistrySessionsOrderTests {
    private func event(
        _ sessionID: String,
        _ name: WorkstreamEvent.HookEventName,
        workspaceID: String,
        at seconds: TimeInterval
    ) -> WorkstreamEvent {
        WorkstreamEvent(
            sessionId: sessionID,
            hookEventName: name,
            source: "claude",
            workspaceId: workspaceID,
            surfaceId: UUID().uuidString,
            transcriptPath: nil,
            cwd: "/Users/example/project",
            ppid: nil,
            receivedAt: Date(timeIntervalSince1970: seconds)
        )
    }

    @MainActor
    @Test func listReflectsNewActivityAndNewSessionsAfterARead() {
        let registry = AgentChatSessionRegistry()
        let workspaceA = UUID().uuidString
        let workspaceB = UUID().uuidString
        registry.noteHookEvent(event("first", .sessionStart, workspaceID: workspaceA, at: 100))
        registry.noteHookEvent(event("second", .sessionStart, workspaceID: workspaceB, at: 200))

        #expect(registry.sessions(workspaceID: nil).map(\.sessionID) == ["second", "first"])

        // Activity on the older session moves it to the front on the next read.
        registry.noteHookEvent(event("first", .userPromptSubmit, workspaceID: workspaceA, at: 300))
        #expect(registry.sessions(workspaceID: nil).map(\.sessionID) == ["first", "second"])

        // A brand-new session shows up without any explicit invalidation.
        registry.noteHookEvent(event("third", .sessionStart, workspaceID: workspaceA, at: 400))
        #expect(registry.sessions(workspaceID: nil).map(\.sessionID) == ["third", "first", "second"])

        // The workspace filter still applies to the cached list.
        #expect(registry.sessions(workspaceID: workspaceA).map(\.sessionID) == ["third", "first"])
        #expect(registry.sessions(workspaceID: workspaceB).map(\.sessionID) == ["second"])
    }

    @MainActor
    @Test func endedSessionsStayListedAndKeepTheirState() {
        let registry = AgentChatSessionRegistry()
        let workspace = UUID().uuidString
        registry.noteHookEvent(event("done", .sessionStart, workspaceID: workspace, at: 100))
        _ = registry.sessions(workspaceID: nil)
        registry.noteHookEvent(event("done", .sessionEnd, workspaceID: workspace, at: 150))

        let listed = registry.sessions(workspaceID: workspace)
        #expect(listed.map(\.sessionID) == ["done"])
        #expect(listed.first?.state == .ended)
    }
}
