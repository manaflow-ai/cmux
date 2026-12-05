import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// The browser chrome takes Helium's sizes, spacing and hover shapes, not Chrome's (Lawrence
/// 2026-10-20: "I actually wanted to match Helium not Chrome ... size, spacing, and the hover
/// effects"). Each number cites the Helium patch it comes from; plans/cmux-next/helium-parity.md
/// has the full table. Colors stay cmux's own.
@MainActor @Suite(.serialized, .closesItsWindows) struct HeliumChromeParityTests {
    private func window(_ size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func chrome(in window: NSWindow) -> BrowserChromeView {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        let chrome = BrowserChromeView(tab: tab)
        chrome.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        window.contentView = chrome
        chrome.layoutSubtreeIfNeeded()
        return chrome
    }

    /// Back, Forward and Reload are a debug switch, off by default (`OmnibarNavigationButtons`): a test that measures
    /// them turns it on. Nil puts the switch back.
    static func showNavigation(_ shows: Bool?) {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register([OmnibarNavigationButtons.setting.descriptor])
        TunableStore.shared.set(OmnibarNavigationButtons.setting.key, shows.map(TunableValue.bool))
    }

    /// Toolbar buttons are a tab tall, as the tab bar's ⋮ above them (Lawrence 2026-11-23: "all buttons need to have same
    /// derived size, which is same height as the tabs"), and keep the tab's hover shape.
    @Test(arguments: DensityPreset.allCases)
    func toolbarButtonsScaleDefaultsSquareAndHover(preset: DensityPreset) {
        Self.showNavigation(true)
        defer { Self.showNavigation(nil) }
        DensityTokens.$scoped.withValue(preset.tokens) {
            let window = window(CGSize(width: 1000, height: 600))
            defer { window.close() }
            let chrome = chrome(in: window)
            let reload = chrome.reloadButton.convert(chrome.reloadButton.bounds, to: nil)
            let row = Metrics.tabHeight
            #expect(OmnibarStyle.buttonSize == row, "\(preset): the buttons are \(OmnibarStyle.buttonSize), a tab is \(row)")
            // Drawn on the window's pixels: a 1x display draws whole points, and the button stays square
            // (a 37.5 pt button drew 38 x 37 there before the sizes snapped once, `OmnibarStyle.onPixels`).
            let drawn = ((row) * window.backingScaleFactor).rounded() / window.backingScaleFactor
            #expect(reload.width == drawn && reload.height == drawn, "\(preset): the reload button is \(reload.size), want \(drawn) (\(row) at \(window.backingScaleFactor)x)")
            // The hover corner is the buttons' one corner, a tab's (`Metrics.buttonCornerRadius`), and the glyph's ink a
            // point under the small icon (Helium's 13 pt at Default; Lucas 2026-11-13).
            // Lucas 2026-11-15: the tab's ratio on the button's own side, one shape at every density.
            #expect(chrome.reloadButton.layer?.cornerRadius == Metrics.buttonCornerRadius(proportionalTo: drawn),
                    "hover corner \(String(describing: chrome.reloadButton.layer?.cornerRadius))")
            #expect(abs(OmnibarStyle.toolbarIconSize * DensityTokens.toolbarGlyphInkRatio
                - Metrics.tokens.toolbarGlyphSize * DensityTokens.toolbarGlyphInkRatio) < 0.001)
        }
    }

    /// The gap is Default's 3 pt scaled to the nearest Retina pixel.
    @Test(arguments: DensityPreset.allCases)
    func toolbarButtonsScaleDefaultsThreePointGap(preset: DensityPreset) {
        Self.showNavigation(true)
        defer { Self.showNavigation(nil) }
        DensityTokens.$scoped.withValue(preset.tokens) {
            let window = window(CGSize(width: 1000, height: 600))
            defer { window.close() }
            let chrome = chrome(in: window)
            let back = chrome.backButton.convert(chrome.backButton.bounds, to: nil)
            let forward = chrome.forwardButton.convert(chrome.forwardButton.bounds, to: nil)
            let reload = chrome.reloadButton.convert(chrome.reloadButton.bounds, to: nil)
            #expect(!chrome.forwardButton.isHiddenOrHasHiddenAncestor, "the debug switch shows the buttons")
            let gap = (3 * CGFloat(preset.omnibarScaleFactor) * 2).rounded() / 2
            #expect(OmnibarStyle.buttonSpacing == gap)
            // One gap between each pair, on the window's pixels (a 1x display drew 2.5 as 2 and 3 pt before).
            let drawn = ((gap) * window.backingScaleFactor).rounded() / window.backingScaleFactor
            #expect(abs(forward.minX - back.maxX - drawn) <= 0.01, "\(preset): back to forward \(forward.minX - back.maxX), want \(drawn)")
            #expect(abs(reload.minX - forward.maxX - drawn) <= 0.01, "\(preset): forward to reload \(reload.minX - forward.maxX), want \(drawn)")
        }
    }

    /// layout-constants.patch: `kLocationBarTrailingIconSize` 18 (Chrome 20),
    /// `kLocationBarMargin` 6 (twice the base padding). The bar is a tab tall (in place of
    /// `kLocationBarHeight` 28; Lucas 2026-12-04), with the chip's corner proportional to its own side.
    @Test func omnibarKeepsHeliumsLocationBarMetrics() {
        DensityTokens.$scoped.withValue(DensityPreset.cozy.tokens) {
            // 18 pt, or what a short bar leaves (Compact's 20 pt bar: 14).
            #expect(OmnibarStyle.trailingIconSize == Metrics.densityToken("omnibarTrailingIconSize"))
            // A tab's height in both address bar layouts, not the density's `omnibarHeight` (Chrome's 34 pt at Default).
            #expect(OmnibarStyle.barHeight == Metrics.tabHeight && OmnibarStyle.barHeight != Metrics.densityToken("omnibarHeight"))
            #expect(OmnibarStyle.chipButtonCornerRadius == (OmnibarStyle.chipSize * 8 / 28 * 2).rounded() / 2)
            #expect(OmnibarStyle.barMargin == 2 * OmnibarStyle.buttonSpacing)
            #expect(OmnibarStyle.buttonSpacing == 2.5, "Compact's 3 pt times 0.9: Default's omnibar is Compact's")
        }
    }

    /// tabs.patch: `kMinimumContentsWidthForCloseButtons` 56 (Chromium 68). A selected tab with 60 pt
    /// of contents is roomy, so at rest it hides its x (cmux shows the x on hover, nxdog9).
    @Test func tabsTakeHeliumsCloseButtonThreshold() {
        DensityTokens.$scoped.withValue(DensityPreset.cozy.tokens) {
            let metrics = TabStripMetrics.standard
            #expect(metrics.closeMinContentsWidth == 56)
            let width = metrics.contentLeadingInset + metrics.contentTrailingInset + 60
            let rest = TabChromeVisibility.resolve(width: width, isPinned: false, isSelected: true, isHovered: false, style: .chrome, metrics: metrics)
            #expect(!rest.showsClose, "a selected tab with 60 pt of contents shows its x at rest")
        }
    }

    /// tabs.patch (tab_close_button.cc): the x's hover is a rounded rect, not Chrome's circle: Helium's 14 pt square with
    /// a 4 pt corner at Default (`HeliumTabCloseButtonTests` checks every density).
    @Test func tabCloseHoverIsHeliumsRoundedSquare() {
        DensityTokens.$scoped.withValue(DensityPreset.cozy.tokens) {
            let metrics = TabStripMetrics.standard
            // tab_close_button.cc: a 4 pt rounded square, the 14 pt visible square itself on a tab under 32 pt.
            #expect(metrics.closePlateSide == 14 && metrics.closeCornerRadius == 4)
            #expect(metrics.closeCornerRadius < metrics.closePlateSide / 2, "a rounded square, not a circle")
        }
    }
}
