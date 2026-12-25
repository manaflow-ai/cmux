import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct ImmersiveOnboardingShadowPathTests {
    @Test func keystrokeHUDPopulatesAndCachesPillShadowPath() throws {
        let hud = KeystrokeHUDNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 100))
        hud.setContent(keys: "⌘ T", label: "New tab")
        hud.layoutSubtreeIfNeeded()

        let first = try #require(hud.pill.layer?.shadowPath)
        #expect(first.boundingBox == hud.pill.bounds)
        #expect((hud.pill.layer?.shadowOpacity ?? 0) > 0)

        hud.needsLayout = true
        hud.layoutSubtreeIfNeeded()
        #expect(hud.pill.layer?.shadowPath === first)

        hud.setContent(keys: "⇧ ⌘ N", label: "Create a brand new workspace")
        hud.layoutSubtreeIfNeeded()
        let updated = try #require(hud.pill.layer?.shadowPath)
        #expect(updated !== first)
        #expect(updated.boundingBox == hud.pill.bounds)
    }

    @Test func sidebarClickPointerPopulatesAndCachesPillShadowPath() throws {
        let pointer = SidebarClickPointerNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 80))
        pointer.layoutSubtreeIfNeeded()

        let first = try #require(pointer.pillView.layer?.shadowPath)
        #expect(first.boundingBox == pointer.pillView.bounds)
        #expect((pointer.pillView.layer?.shadowOpacity ?? 0) > 0)

        pointer.needsLayout = true
        pointer.layoutSubtreeIfNeeded()
        #expect(pointer.pillView.layer?.shadowPath === first)
    }

    @Test func visitCoachmarkBubbleMatchesShadowPathToShapePath() throws {
        let card = VisitCoachmarkCardNSView(frame: NSRect(x: 0, y: 0, width: 460, height: 100), onQuickFill: {})
        card.layoutSubtreeIfNeeded()

        let first = try #require(card.bubbleLayer.shadowPath)
        // The same outline: a shape layer hands back its own copy of the path it was given.
        #expect(first == card.bubbleLayer.path)
        #expect(card.bubbleLayer.shadowOpacity > 0)

        card.needsLayout = true
        card.layoutSubtreeIfNeeded()
        #expect(card.bubbleLayer.shadowPath === first)

        card.frame = NSRect(x: 0, y: 0, width: 520, height: 100)
        card.layoutSubtreeIfNeeded()
        let resized = try #require(card.bubbleLayer.shadowPath)
        #expect(resized !== first)
        #expect(resized == card.bubbleLayer.path)
    }
}
