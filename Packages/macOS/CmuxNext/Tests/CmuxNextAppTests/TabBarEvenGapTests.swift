import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextDesignTestSupport
import Testing

/// Lawrence 2026-11-30: "the space above/below the tabs in tabbar (needs to be even with space under the omnibar)". One
/// gap, the strip's (`PaneChromeMetrics.tabGap`, the density's `browserRowGap`), sits above the tab pills, under them (to
/// the strip's bottom, where a terminal pane's content starts), from them to the omnibar, and from the omnibar to the
/// page. His Compact window drew 2.5 pt above the tab, 3.5 pt from it to the omnibar and 2.5 pt under the omnibar (a
/// second token, `tabToOmnibarGap`), and Default 5, 6 and 6 (`omnibarRowGap`).
///
/// The views are the app's own (`TabStripView` over `BrowserChromeView`, stacked as a pane stacks them) in a 2x window, so
/// a half-point gap measures as itself on a 1x fleet display. Every built-in density, a custom one, a lower pane's strip and
/// the window's top row (under the lit rim, as the app lays it), in dark and in light.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct TabBarEvenGapTests {
    /// Every built-in density and a custom one with a wider strip padding than any built-in. Nonisolated: the test's
    /// arguments are read before it runs on the main actor.
    nonisolated static var densities: [DensityTokens] {
        let cozy = DensityPreset.cozy.tokens
        let custom = DensityTokens(id: "custom-roomy", name: "Custom roomy", basedOn: DensityPreset.cozy.rawValue, level: cozy.level,
                                   spacing: cozy.spacing, fontSize: cozy.fontSize, tokens: cozy.tokens.merging(["browserRowGap": 7]) { $1 })
        return DensityPreset.allCases.map(\.tokens) + [custom]
    }

    /// The four gaps in points, measured from the drawn frames.
    struct Gaps: CustomStringConvertible {
        /// The pane's top edge (the strip's top, or under the window's rim in the top row) to the tab pill.
        var aboveTab: CGFloat
        /// The tab pill to the strip's bottom: where a terminal pane's content starts.
        var underTab: CGFloat
        /// The tab pill to the omnibar.
        var tabToOmnibar: CGFloat
        /// The omnibar to the page.
        var underOmnibar: CGFloat

        var description: String {
            "above tab \(aboveTab), under tab \(underTab), tab to omnibar \(tabToOmnibar), under omnibar \(underOmnibar)"
        }
    }

    private func measure(density: DensityTokens, topRow: Bool, appearance: NSAppearance.Name) throws -> (gaps: Gaps, token: CGFloat) {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.tabBarPosition, design.titlebar)
        defer { (design.densityTokens, design.tabBarPosition, design.titlebar) = saved }
        design.densityTokens = density
        design.tabBarPosition = .top
        design.titlebar = .minimal
        _ = NSApplication.shared
        let style: NSWindow.StyleMask = topRow ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.borderless]
        let window = TwoXWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: style, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let size = window.contentView?.bounds.size ?? NSSize(width: 1000, height: 600)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        window.contentView = root
        let scale = window.backingScaleFactor
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: scale)
        let strip = TabStripView(model: TabStripModel(tabs: [TabItem(id: TabID("terminal"), title: "lawrence@mac:~/fun"),
                                                             TabItem(id: TabID("page"), title: "Google")],
                                                      selectedID: TabID("page")))
        strip.dragsWindowFromEmptySpace = false
        // In the window's top row the main pane's card, and so its strip, starts under the window's lit rim
        // (`WindowTitlebar.topRowStripCardTop`), as the app lays it out.
        let cardTop = topRow ? WindowTitlebar.topRowStripCardTop(in: window) : 0
        strip.frame = NSRect(x: 0, y: size.height - cardTop - stripHeight, width: size.width, height: stripHeight)
        root.addSubview(strip)
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://google.com")))
        let chrome = BrowserChromeView(tab: tab)
        chrome.meetsTabStrip = true // the strip sits right above the toolbar, as the pane says
        chrome.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height - cardTop - stripHeight)
        root.addSubview(chrome)
        root.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()
        chrome.layoutSubtreeIfNeeded()

        // Window coordinates, y up.
        let pill = strip.convert(try #require(strip.firstTabPillFrame), to: nil)
        let stripRect = strip.convert(strip.bounds, to: nil)
        let bar = chrome.addressBar.convert(chrome.addressBar.bounds, to: nil)
        let page = chrome.contentContainer.convert(chrome.contentContainer.bounds, to: nil)
        // The omnibar centers in the row's toolbar buttons when they are the taller; that centering is the buttons' room,
        // not a gap (`PaneChromeEvenGapTests`).
        let centering = (max(chrome.addressBar.bounds.height, chrome.reloadButton.bounds.height) - chrome.addressBar.bounds.height) / 2
        // Above the tab: from the strip's top in a lower pane, from under the window's lit rim in the top row.
        let top = topRow ? size.height - WindowTitlebar.topRowRim(in: window) : stripRect.maxY
        let gaps = Gaps(aboveTab: top - pill.maxY, underTab: pill.minY - stripRect.minY,
                        tabToOmnibar: pill.minY - bar.maxY - centering, underOmnibar: bar.minY - page.maxY - centering)
        return (gaps, PaneChromeMetrics.current.tabGap(scale: scale))
    }

    @Test(arguments: TabBarEvenGapTests.densities.map(\.id), [false, true])
    func theTabBarAndTheOmnibarShareOneGap(densityID: String, topRow: Bool) throws {
        let density = try #require(Self.densities.first { $0.id == densityID })
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let (gaps, token) = try measure(density: density, topRow: topRow, appearance: appearance)
            let at = "\(density.id) \(topRow ? "top row" : "lower pane") \(appearance.rawValue)"
            print("TABBAR-EVEN|\(at)|token \(token)|\(gaps)")
            // On the 2x pixel grid the gaps are exact half points: any difference is a real one.
            let pixel: CGFloat = 0.01
            #expect(abs(gaps.aboveTab - token) <= pixel, "\(at): \(gaps.aboveTab) pt above the tab, the gap is \(token) (\(gaps))")
            #expect(abs(gaps.underTab - token) <= pixel, "\(at): \(gaps.underTab) pt under the tab, the gap is \(token) (\(gaps))")
            #expect(abs(gaps.tabToOmnibar - token) <= pixel, "\(at): \(gaps.tabToOmnibar) pt from the tab to the omnibar, the gap is \(token) (\(gaps))")
            #expect(abs(gaps.underOmnibar - token) <= pixel, "\(at): \(gaps.underOmnibar) pt under the omnibar, the gap is \(token) (\(gaps))")
        }
    }
}
