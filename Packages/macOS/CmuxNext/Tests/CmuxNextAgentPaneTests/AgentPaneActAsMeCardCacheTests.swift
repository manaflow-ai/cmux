import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor
struct AgentPaneActAsMeCardCacheTests {
    @Test func skipsRedundantCardRebuildsAndBadgeRendersWhenGrantStateUnchanged() {
        let grant = AgentPaneActAsMe()
        let cardView = AgentPaneActAsMeCardView(grant: grant)
        let badge = AgentPaneActAsMeBadge(grant: grant)
        defer { badge.stop() }

        #expect(cardView.rebuildApplyCount == 1)
        #expect(badge.renderApplyCount == 1)

        cardView.rebuild()
        badge.render()
        #expect(cardView.rebuildApplyCount == 1)
        #expect(badge.renderApplyCount == 1)

        grant.turnOn(.init())
        cardView.rebuild()
        badge.render()
        #expect(cardView.rebuildApplyCount == 2)
        #expect(badge.renderApplyCount == 2)

        cardView.rebuild()
        badge.render()
        #expect(cardView.rebuildApplyCount == 2)
        #expect(badge.renderApplyCount == 2)

        grant.turnOff()
        cardView.rebuild()
        badge.render()
        #expect(cardView.rebuildApplyCount == 3)
        #expect(badge.renderApplyCount == 3)
    }
}
