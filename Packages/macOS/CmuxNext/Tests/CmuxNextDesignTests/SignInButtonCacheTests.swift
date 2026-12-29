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

    @Test func densityChangeBeforeRefreshDoesNotPoisonCachedTitleWidth() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let button = DensityTokens.$scoped.withValue(compact) {
            SignInButton(title: "Sign In", onSignIn: {})
        }
        var widthMeasures = 0
        button.measureTitleWidth = { attr in
            widthMeasures += 1
            return ceil(attr.size().width)
        }

        let compactSize = DensityTokens.$scoped.withValue(compact) {
            button.intrinsicContentSize
        }
        #expect(widthMeasures == 1)

        // Change active density before refresh() runs: intrinsicContentSize must not poison
        // cachedTitleWidth with the old compact-font width under the new roomy textSize.
        DensityTokens.$scoped.withValue(roomy) {
            let staleRead = button.intrinsicContentSize
            #expect(widthMeasures == 2)

            button.refresh()
            let refreshedSize = button.intrinsicContentSize
            #expect(widthMeasures == 3)
            #expect(refreshedSize.width > staleRead.width)
            #expect(refreshedSize.width > compactSize.width)

            // Subsequent reads at the refreshed density hit the cache cleanly.
            let cachedSize = button.intrinsicContentSize
            #expect(widthMeasures == 3)
            #expect(cachedSize == refreshedSize)
        }
    }
}
