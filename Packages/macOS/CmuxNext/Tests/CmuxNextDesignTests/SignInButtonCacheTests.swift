import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct SignInButtonCacheTests {
    @Test func cachesAttributedTitleAndWidthAcrossHoverAndHighlight() {
        _ = NSApplication.shared
        let button = SignInButton(title: "Sign In", onSignIn: {})
        var titleBuilds = 0
        var widthMeasures = 0
        button.makeAttributedTitle = { text, font, ink in
            titleBuilds += 1
            return NSAttributedString(string: text, attributes: [.foregroundColor: ink, .font: font])
        }
        button.measureTitleWidth = { attr in
            widthMeasures += 1
            return ceil(attr.size().width)
        }

        // First intrinsicContentSize measures once; repeated calls hit cache.
        let s1 = button.intrinsicContentSize
        let s2 = button.intrinsicContentSize
        #expect(s1 == s2)
        #expect(widthMeasures == 1)

        // Highlighting changes background fill, keeping title ink unchanged -> skips NSAttributedString rebuild.
        button.isHighlighted = true
        button.isHighlighted = false
        button.refresh()
        #expect(titleBuilds == 0)

        // Retitling invalidates title and width caches cleanly.
        button.retitle("Sign In to Claude")
        #expect(titleBuilds == 1)
        let s3 = button.intrinsicContentSize
        #expect(widthMeasures == 2)
        #expect(s3.width > s1.width)

        // Disabling changes title ink and invalidates once; redundant disable is a no-op.
        button.isEnabled = false
        #expect(titleBuilds == 2)
        button.isEnabled = false
        #expect(titleBuilds == 2)
    }
}
