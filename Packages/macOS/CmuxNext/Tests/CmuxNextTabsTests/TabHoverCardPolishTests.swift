import AppKit
import CmuxNextDesign
import CmuxNextResources
@testable import CmuxNextTabs
import Foundation
import Testing

/// The #64979 readback of Leo's "this hover preview is a bit stuff" (ask-41ab071a20): an agent chat's status keeps its
/// model whole (on a second line when the row is too narrow, never "Needs input · 40s · O…"), and a quiet tab's memory
/// row draws no 1 pt bar specks at its trailing edge.
@MainActor @Suite(.serialized) struct TabHoverCardPolishTests {
    @Test func aLongModelWrapsWholeInsteadOfBeingCut() {
        var item = TabItem(id: TabID("t-model"), title: "Chat", subtitle: "~/x", icon: .icon(.agentChat))
        let model = "claude-opus-5-5-with-a-long-suffix"
        item.hover = TabHoverFacts(kind: .agentChat, activity: .needsInput, since: Date().addingTimeInterval(-40), model: model)
        let card = TabHoverCardView()
        card.configure(.tab(item))
        let text = card.statusRow.shownText
        #expect(text.contains(model), "the model whole: \(text)")
        #expect(text.contains("\n"), "too wide for one line, so the model goes on the second: \(text)")
    }

    @Test func aShortStatusStaysOnOneLine() {
        var item = TabItem(id: TabID("t-short"), title: "Chat", subtitle: "~/x", icon: .icon(.agentChat))
        item.hover = TabHoverFacts(kind: .agentChat, activity: .idle, since: Date(), model: "O5")
        let card = TabHoverCardView()
        card.configure(.tab(item))
        #expect(!card.statusRow.shownText.contains("\n"), "one line: \(card.statusRow.shownText)")
    }

    @Test func aQuietTabDrawsNoBarSpecks() {
        // A chat's card (a tab of no kind has no memory row, `TabHoverCardLines.memory`, and so no bars to hide).
        var item = TabItem(id: TabID("t-quiet"), title: "Chat", subtitle: "~/x", icon: .icon(.agentChat))
        item.hover = TabHoverFacts(kind: .agentChat, activity: .idle, since: Date(), model: "O5")
        let card = TabHoverCardView()
        card.configure(.tab(item))
        let usage = ResourceUsage(cpu: 0.01, memoryBytes: 40 << 20)
        card.setResources(ResourceReport(tabs: [TabResourceReport(id: item.id.rawValue, title: "", kind: .webkit, usage: usage,
                                                                  processCount: 1, sharedWithTabs: 0, available: true)],
                                         total: usage, processCount: 1))
        #expect(!card.memoryRow.isHidden, "a chat's card has no memory row")
        #expect(card.memoryRow.accessoryView.isHidden, "1% of a core draws no bars")
    }
}
