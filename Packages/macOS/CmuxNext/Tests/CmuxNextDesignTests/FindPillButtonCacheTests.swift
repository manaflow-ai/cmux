import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct FindPillButtonCacheTests {
    @Test func skipsAttributedTitleRebuildWhenResolvedInkIsUnchanged() {
        _ = NSApplication.shared
        let button = FindPillButton(image: nil, title: "Aa", toggle: true, target: nil, action: #selector(NSObject.description))
        var builds = 0
        button.makeAttributedTitle = { text, font, ink in
            builds += 1
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
        }

        button.applyColors()
        #expect(builds == 1)

        // Repeat applyColors and no-op state/isEnabled writes skip rebuilding.
        button.applyColors()
        button.state = .off
        button.isEnabled = true
        #expect(builds == 1)

        // Toggling on switches to litGlyph ink once; repeated appearance pass with same ink reuses cache.
        button.state = .on
        #expect(builds == 2)
        button.viewDidChangeEffectiveAppearance()
        #expect(builds == 2)
    }
}
