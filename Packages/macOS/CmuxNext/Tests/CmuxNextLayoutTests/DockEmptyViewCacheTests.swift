import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor
@Suite struct DockEmptyViewCacheTests {
    @Test func dockEmptyViewCachesButtonTitlesAcrossRepeatLifecycleCallsAndInvalidatesOnAppearanceAndDensity() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-dock-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let view = DensityTokens.$scoped.withValue(compact) {
            DockEmptyView()
        }
        view.appearance = NSAppearance(named: .aqua)

        var titleBuilds = 0
        view.makeButtonTitle = { title, font, color in
            titleBuilds += 1
            return NSAttributedString(string: title, attributes: [.foregroundColor: color, .font: font])
        }
        var colorApplies = 0
        view.onApplyColors = { colorApplies += 1 }

        DensityTokens.$scoped.withValue(compact) {
            view.viewDidChangeEffectiveAppearance()
            let firstApplies = colorApplies
            let firstBuilds = titleBuilds

            // Repeat appearance/unhide/window passes with identical theme + density skip work.
            view.viewDidChangeEffectiveAppearance()
            view.viewDidUnhide()
            view.viewDidMoveToWindow()
            #expect(colorApplies == firstApplies)
            #expect(titleBuilds == firstBuilds)

            // Appearance flip invalidates color key and rebuilds titles.
            view.appearance = NSAppearance(named: .darkAqua)
            view.viewDidChangeEffectiveAppearance()
            #expect(colorApplies == firstApplies + 1)
            #expect(titleBuilds == firstBuilds + 3)

            // Chief title change invalidates key and rebuilds titles.
            view.configureChief(title: "Open Chief", conversation: { nil }, open: { _ in })
            #expect(colorApplies == firstApplies + 2)
            #expect(titleBuilds == firstBuilds + 6)
        }

        // Density/font change invalidates font in key and rebuilds titles.
        let beforeDensityApplies = colorApplies
        let beforeDensityBuilds = titleBuilds
        DensityTokens.$scoped.withValue(roomy) {
            view.viewDidChangeEffectiveAppearance()
        }
        #expect(colorApplies == beforeDensityApplies + 1)
        #expect(titleBuilds == beforeDensityBuilds + 3)
    }

    @Test func dockEmptyButtonCoalescesPaletteRedrawAndCachesIntrinsicBaseSize() {
        _ = NSApplication.shared
        let button = DockEmptyButton(title: "New Chat", target: nil, action: nil)
        button.appearance = NSAppearance(named: .aqua)

        var redraws = 0
        button.onRedraw = { redraws += 1 }
        var baseMeasures = 0
        button.measureBaseSize = {
            baseMeasures += 1
            return NSSize(width: 90, height: 20)
        }

        let title = NSAttributedString(string: "New Chat", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        button.setPalette(fill: .controlBackgroundColor, hover: .selectedControlColor, tint: .labelColor, attributedTitle: title)
        #expect(redraws == 1)

        // Repeat identical palette and appearance skips layer redraw.
        button.setPalette(fill: .controlBackgroundColor, hover: .selectedControlColor, tint: .labelColor, attributedTitle: title)
        button.viewDidChangeEffectiveAppearance()
        #expect(redraws == 1)

        // Appearance flip invalidates resolved dynamic background color.
        button.appearance = NSAppearance(named: .darkAqua)
        button.viewDidChangeEffectiveAppearance()
        #expect(redraws == 2)

        // Repeated intrinsicContentSize reads (as during dock resize) hit cached base size.
        let s1 = button.intrinsicContentSize
        let s2 = button.intrinsicContentSize
        #expect(baseMeasures == 1)
        #expect(s1 == s2)

        // Changing title invalidates cached base size.
        button.title = "New Terminal"
        _ = button.intrinsicContentSize
        #expect(baseMeasures == 2)

        // Explicit invalidateIntrinsicContentSize clears cached base size.
        button.invalidateIntrinsicContentSize()
        _ = button.intrinsicContentSize
        #expect(baseMeasures == 3)
    }
}
