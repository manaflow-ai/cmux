import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import MessagesLabHome
import Testing

/// ``HomeFilterChip`` caches its attributed title + xmark symbol across repeat `applyTint()` calls,
/// and ``HomeLinkPreviewCardView`` caches resolved kind symbols across chip hovers without caching `nil`.
@MainActor @Suite struct HomeFilterChipAndLinkPreviewCacheTests {
    private final class Flag { var enabled = false }

    @Test func homeFilterChipCachesXmarkAcrossRepeatApplyTintAndInvalidatesOnMetricsChange() {
        let m1 = HomeSidebarHeaderMetrics.standard
        var m2 = m1
        m2.chipFontSize += 2
        m2.chipGlyphSize += 2
        let chip = HomeFilterChip(title: "Unread", metrics: m1)
        var lookups = 0
        let allowSymbol = Flag()
        chip.resolveXmarkSymbol = { _, _ in
            lookups += 1
            return allowSymbol.enabled ? NSImage(size: NSSize(width: 9, height: 9)) : nil
        }

        // Force fresh miss (returns nil -> must not cache).
        chip.metrics = m2
        #expect(lookups == 1)
        chip.applyTint()
        #expect(lookups == 2)

        // Once symbol resolves, repeat applyTint() hits cache.
        allowSymbol.enabled = true
        chip.applyTint()
        chip.applyTint()
        chip.applyTint()
        #expect(lookups == 3)

        // Changing glyph/font metrics invalidates and resolves once.
        chip.metrics = m1
        chip.applyTint()
        #expect(lookups == 4)
    }

    @Test func homeLinkPreviewCardCachesKindSymbolsWithoutCachingNilMisses() throws {
        let card = HomeLinkPreviewCardView()
        var lookups: [String] = []
        let allowWorkspace = Flag()
        card.resolveSymbol = { name in
            lookups.append(name)
            if name == HomeLinkChipKind.workspace.symbolName, !allowWorkspace.enabled { return nil }
            return NSImage(size: NSSize(width: 14, height: 14))
        }

        card.configure(HomeLinkPreview(kind: .terminal, title: "First"))
        let first = try #require(card.icon.image)
        card.configure(HomeLinkPreview(kind: .terminal, title: "Second"))
        let second = try #require(card.icon.image)
        #expect(ObjectIdentifier(first) == ObjectIdentifier(second))
        #expect(lookups == [HomeLinkChipKind.terminal.symbolName])

        // Nil miss retries until available, then caches.
        card.configure(HomeLinkPreview(kind: .workspace, title: "WS 1"))
        #expect(card.icon.image == nil)
        allowWorkspace.enabled = true
        card.configure(HomeLinkPreview(kind: .workspace, title: "WS 2"))
        let ws1 = try #require(card.icon.image)
        card.configure(HomeLinkPreview(kind: .workspace, title: "WS 3"))
        let ws2 = try #require(card.icon.image)
        #expect(ObjectIdentifier(ws1) == ObjectIdentifier(ws2))
        #expect(lookups == [
            HomeLinkChipKind.terminal.symbolName,
            HomeLinkChipKind.workspace.symbolName,
            HomeLinkChipKind.workspace.symbolName,
        ])
    }
}
