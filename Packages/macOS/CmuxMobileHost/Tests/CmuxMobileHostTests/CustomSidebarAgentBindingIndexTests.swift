import CmuxAgentChat
import CmuxMobileHost
import Foundation
import Testing

@Suite("Custom sidebar agent binding index")
struct CustomSidebarAgentBindingIndexTests {
    @Test("Binds a panel record even when its workspace is unknown")
    func panelBinding() {
        let workspaceID = UUID()
        let panelID = UUID()
        let panelRecord = makeRecord(sessionID: "panel", panelID: panelID)
        let fallbackRecord = makeRecord(sessionID: "fallback", workspaceID: workspaceID)
        let index = CustomSidebarAgentBindingIndex(records: [panelRecord, fallbackRecord])

        let bindings = index.bindings(workspaceId: workspaceID, panelIds: [panelID])

        #expect(bindings.map { $0.0.sessionID } == ["panel", "fallback"])
        #expect(bindings.map { $0.1 } == [panelID, nil])
    }

    @Test("Falls back to an unbound workspace record")
    func workspaceFallback() {
        let workspaceID = UUID()
        let record = makeRecord(sessionID: "workspace", workspaceID: workspaceID)
        let index = CustomSidebarAgentBindingIndex(records: [record])

        let bindings = index.bindings(workspaceId: workspaceID, panelIds: [])

        #expect(bindings.map { $0.0.sessionID } == ["workspace"])
        #expect(bindings.first?.1 == nil)
    }

    @Test("Preserves registry order across panel and workspace bindings")
    func globalOrdering() {
        let workspaceID = UUID()
        let firstPanelID = UUID()
        let secondPanelID = UUID()
        let records = [
            makeRecord(sessionID: "first-panel", panelID: firstPanelID),
            makeRecord(sessionID: "workspace", workspaceID: workspaceID),
            makeRecord(sessionID: "second-panel", panelID: secondPanelID),
        ]
        let index = CustomSidebarAgentBindingIndex(records: records)

        let bindings = index.bindings(
            workspaceId: workspaceID,
            panelIds: [firstPanelID, secondPanelID]
        )

        #expect(bindings.map { $0.0.sessionID } == ["first-panel", "workspace", "second-panel"])
    }

    @Test("Limits the result to 24 records")
    func resultLimit() {
        let workspaceID = UUID()
        let records = (0..<30).map {
            makeRecord(sessionID: "session-\($0)", workspaceID: workspaceID)
        }
        let index = CustomSidebarAgentBindingIndex(records: records)

        let bindings = index.bindings(workspaceId: workspaceID, panelIds: [])

        #expect(bindings.count == 24)
        #expect(bindings.first?.0.sessionID == "session-0")
        #expect(bindings.last?.0.sessionID == "session-23")
    }

    private func makeRecord(
        sessionID: String,
        workspaceID: UUID? = nil,
        panelID: UUID? = nil
    ) -> AgentChatSessionRecord {
        AgentChatSessionRecord(
            sessionID: sessionID,
            agentKind: .claude,
            workspaceID: workspaceID?.uuidString,
            surfaceID: panelID?.uuidString,
            state: .idle,
            lastActivityAt: Date(timeIntervalSince1970: 1_000)
        )
    }
}
