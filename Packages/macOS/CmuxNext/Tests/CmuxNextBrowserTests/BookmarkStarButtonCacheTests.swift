import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextIcons
import Testing

@MainActor
@Suite struct BookmarkStarButtonCacheTests {
    @Test func bookmarkStarCachesGlyphsAcrossStateTogglesAndTintAcrossRedraws() {
        _ = NSApplication.shared
        let button = BookmarkStarButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        button.appearance = NSAppearance(named: .aqua)

        var glyphLookups = 0
        button.resolveGlyph = { active, size in
            glyphLookups += 1
            return NSImage.icon(active ? .browserOmniboxStarActive : .browserOmniboxStar, size: size)
        }
        var tintApplies = 0
        button.onApplyTint = { tintApplies += 1 }

        // Each state resolves its glyph once; toggling back reuses the cached glyph.
        button.state = .off
        #expect(glyphLookups == 1)
        button.state = .on
        #expect(glyphLookups == 2)
        button.state = .off
        #expect(glyphLookups == 2)
        button.state = .on
        #expect(glyphLookups == 2)

        // updateLayer caches tint at unchanged appearance and updates on appearance flip.
        button.updateLayer()
        #expect(tintApplies == 1)
        button.updateLayer()
        #expect(tintApplies == 1)

        button.appearance = NSAppearance(named: .darkAqua)
        button.needsDisplay = false
        button.viewDidChangeEffectiveAppearance()
        #expect(button.needsDisplay)
        button.updateLayer()
        #expect(tintApplies == 2)
    }
}
