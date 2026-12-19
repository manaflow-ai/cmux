import AppKit
import CmuxHomeCore
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextHome
@testable import CmuxNextSettings
@testable import MessagesLabHome
import Testing

/// Exercise the native transcript and the display event sent to agent and subagent pages
/// with the same settings, including a preview that differs from the saved file.
@MainActor @Suite(.serialized) struct ChatFontSizeTests {
    @Test func messagesAndDraftsShareTheAgentPagesPointSize() {
        let design = DesignSettings.shared
        let saved = (design.chatFontSize, design.chiefZoom, design.agentPaneZoom)
        defer { (design.chatFontSize, design.chiefZoom, design.agentPaneZoom) = saved }
        let applier = SettingsApplier(registry: ActionRegistry(catalog: []))
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        defer { store.stop() }
        let file: JSONValue = ["agentPane": ["display": ["font": ["size": .number(17)]]]]
        let key = "agentPane.display.font.size"

        func check(_ font: JSONValue, points: Double?, chiefZoom: Double = 1) {
            let root: JSONValue = [
                "agentPane": ["display": ["font": font], "zoom": .number(0.8)],
                "home": ["chiefZoom": .number(chiefZoom)],
            ]
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            applier.applyChatSizing(snapshot)
            let display = AgentPaneDisplaySetting(fileRoot: file, lookRoot: snapshot.root)
            #expect(display.values[key]?.doubleValue == points)
            let view = HomeNativeTranscriptView(store: store, conversation: ConversationID("conv_size"), me: ParticipantID("user_me"))
            defer { view.stop() }
            let zoom = view.transcript.zoom
            let target = CGFloat((points ?? 14) * chiefZoom) * Typography.chatUserScale * Typography.homeChatDensityScale
            #expect(abs(Fixture.bodyFont.pointSize * zoom - target) < 0.001)
            #expect(abs(ComposeView.font.pointSize * zoom - target) < 0.001)
        }

        check(["size": .number(10)], points: 10)
        check(["size": .number(28)], points: 28)
        check(["size": .number(18)], points: 18, chiefZoom: 1.2)
        check(["size": .number(29)], points: nil)
        check(["size": .string("large")], points: nil)
        check(.object([:]), points: nil)
    }
}
