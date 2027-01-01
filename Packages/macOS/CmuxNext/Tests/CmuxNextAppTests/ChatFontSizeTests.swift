import AppKit
import CmuxHomeCore
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextHome
@testable import CmuxNextPages
@testable import CmuxNextSettings
@testable import MessagesLabHome
import Testing

/// Exercise the native transcript and the display event sent to agent and subagent pages
/// with the same settings, including a preview that differs from the saved file.
@MainActor @Suite(.serialized) struct ChatFontSizeTests {
    @Test func messagesAndDraftsShareTheAgentPagesPointSize() {
        let design = DesignSettings.shared
        let saved = (design.chatFontSize, design.chiefZoom, design.agentPaneZoom, design.uiScale)
        defer { (design.chatFontSize, design.chiefZoom, design.agentPaneZoom, design.uiScale) = saved }
        let applier = SettingsApplier(registry: ActionRegistry(catalog: []))
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        defer { store.stop() }
        // An agent or subagent chat page: its text is the Chat Font Size in CSS px times the page zoom, which is
        // App Zoom (`app.uiScale`) times the pane's Agent Chat Zoom (AgentPaneView.applyZoom).
        let agentPage = PageWebView(descriptor: .files, routes: [])
        let file: JSONValue = ["agentPane": ["display": ["font": ["size": .number(17)]]]]
        let key = "agentPane.display.font.size"

        func check(_ font: JSONValue, points: Double?, chiefZoom: Double = 1, agentZoom: Double = 0.8, uiScale: Double = 1) {
            let root: JSONValue = [
                "app": ["uiScale": .number(uiScale)],
                "agentPane": ["display": ["font": font], "zoom": .number(agentZoom)],
                "home": ["chiefZoom": .number(chiefZoom)],
            ]
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            // App Zoom reaches DesignSettings through the full applier; mirror its clamp here.
            design.uiScale = DesignSettings.clampedUIScale(CGFloat(snapshot.uiScale))
            applier.applyChatSizing(snapshot)
            let display = AgentPaneDisplaySetting(fileRoot: file, lookRoot: snapshot.root)
            #expect(display.values[key]?.doubleValue == points)
            let view = HomeNativeTranscriptView(store: store, conversation: ConversationID("conv_size"), me: ParticipantID("user_me"))
            defer { view.stop() }
            let zoom = view.transcript.zoom
            let user = Typography.chatUserScale * Typography.homeChatDensityScale
            let target = CGFloat((points ?? 14) * uiScale * chiefZoom) * user
            #expect(abs(Fixture.bodyFont.pointSize * zoom - target) < 0.001)
            #expect(abs(ComposeView.font.pointSize * zoom - target) < 0.001)
            // With both chat zooms equal, Chief draws the agent page's point size at every App Zoom.
            if let agentPage {
                agentPage.additionalZoom = design.agentPaneZoom
                let agent = CGFloat(points ?? 14) * CGFloat(agentPage.pageZoom) * user
                let chief = Fixture.bodyFont.pointSize * zoom
                #expect(abs(chief - agent) < 0.001 || chiefZoom != agentZoom, "Chief \(chief) pt vs agent \(agent) pt at App Zoom \(uiScale)")
            }
        }

        check(["size": .number(10)], points: 10)
        check(["size": .number(28)], points: 28)
        check(["size": .number(18)], points: 18, chiefZoom: 1.2)
        check(["size": .number(29)], points: nil)
        check(["size": .string("large")], points: nil)
        check(.object([:]), points: nil)
        // App Zoom other than 100% scales Chief and the agent page alike (the customer's mismatch).
        for uiScale in [0.9, 1, 1.25] {
            check(["size": .number(14)], points: 14, agentZoom: 1, uiScale: uiScale)
            check(["size": .number(18)], points: 18, chiefZoom: 1.1, agentZoom: 1.1, uiScale: uiScale)
        }
    }
}
