import CmuxAgentChat
import Foundation
import Testing
@testable import CmuxMobileHost

@Suite("Custom sidebar agent bindings")
struct CustomSidebarAgentBindingIndexTests {
    @Test("surface bindings win over workspace fallback and preserve newest order")
    func surfaceBindingsWin() {
        let workspaceID = UUID()
        let panelID = UUID()
        let records = [
            record(sessionID: "surface", workspaceID: "other", surfaceID: panelID.uuidString),
            record(sessionID: "workspace", workspaceID: workspaceID.uuidString),
            record(sessionID: "unrelated", workspaceID: workspaceID.uuidString, surfaceID: UUID().uuidString)
        ]
        let bindings = CustomSidebarAgentBindingIndex(records: records).bindings(
            workspaceId: workspaceID,
            panelIds: [panelID]
        )

        #expect(bindings.map(\.0.sessionID) == ["surface", "workspace"])
        #expect(bindings.map(\.1) == [panelID, nil])
    }

    private func record(sessionID: String, workspaceID: String?, surfaceID: String? = nil) -> AgentChatSessionRecord {
        AgentChatSessionRecord(
            sessionID: sessionID,
            agentKind: .codex,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            state: .idle,
            lastActivityAt: Date(timeIntervalSince1970: 0)
        )
    }
}
