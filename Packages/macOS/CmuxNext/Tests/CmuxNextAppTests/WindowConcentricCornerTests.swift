import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// Lawrence 2026-11-07, on a shot of the window's top-right corner: "we are not concentric with macos
/// window, we need to from first principles, make it all concentric with macos windows by default (but
/// still configurable)"; then "concentricity padding on top of tabbar is bad" and, of the ⋮ there,
/// "needs to be concentric (related to window concentricity)".
///
/// A card inset from a rounded window reads as part of it only when the two corners share a center:
/// the card's radius is the window's less the inset, and the inset is the same on both sides of the
/// corner. The 8 pt main pane 6 pt inside the 16 pt window (concentric: 10 pt) left a gap that widened
/// toward the corner, and its top sat 4 pt down against 6 pt at the side.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct WindowConcentricCornerTests {
    private func load(radius: Double? = nil) {
        let design = DesignSettings.shared
        design.densityTokens = .compact
        design.chromeStyle = .shell
        var paneChrome = design.paneChrome
        paneChrome.cornerRadius = radius.map { CGFloat($0) }
        design.setPaneChrome(paneChrome)
    }

    /// AppKit's titled-window corner per macOS major: 16 pt from macOS 26, 10 pt before.
    @Test(arguments: [(14, 10.0), (15, 10.0), (26, 16.0), (27, 16.0)])
    func theWindowRadiusFollowsTheMacOSVersion(major: Int, radius: Double) {
        #expect(Metrics.standardWindowCornerRadius(macOSMajor: major) == CGFloat(radius))
    }

    /// The window corner the chrome is concentric with is the one AppKit draws. macOS 15.7.4 reports a
    /// 12 pt `_cornerRadius` but draws a 10 pt corner (measured from the window's pixels on a macOS 15
    /// runner, 2026-11-08); macOS 26 reports and draws 16 pt, and more under a toolbar (20, 26).
    @Test(arguments: [(15, 12.0 as Double?, 10.0), (14, 12.0, 10.0), (15, nil, 10.0), (26, 16.0, 16.0), (26, 26.0, 26.0),
                      (27, nil, 16.0)] as [(Int, Double?, Double)])
    func theWindowRadiusIsTheDrawnOne(major: Int, reported: Double?, drawn: Double) {
        #expect(Metrics.drawnWindowCornerRadius(reported: reported.map { CGFloat($0) }, macOSMajor: major) == CGFloat(drawn),
                "macOS \(major) reports \(String(describing: reported))")
    }

    /// The running Mac's fallback matches what AppKit reports for a titled window here.
    @Test func theFallbackIsWhatAppKitDraws() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        #expect(window.frameCornerRadius == Metrics.standardWindowCornerRadius)
    }

    /// The pure rule: the window's radius less the inset; a square (fullscreen) window keeps the
    /// titled one's; a set radius wins, at most the window's.
    @Test(arguments: [(16.0, 6.0, nil, 10.0), (10.0, 6.0, nil, 4.0), (26.0, 6.0, nil, 20.0), (16.0, 20.0, nil, 0.0),
                      (16.0, 6.0, 12.0, 12.0), (16.0, 6.0, 20.0, 16.0), (0.0, 6.0, 12.0, 12.0)] as [(Double, Double, Double?, Double)])
    func aCardIsTheWindowRadiusLessItsInset(window: Double, inset: Double, setting: Double?, expected: Double) {
        let radius = Metrics.windowConcentricCornerRadius(windowCornerRadius: window, edgeInset: inset, setting: setting.map { CGFloat($0) })
        #expect(radius == CGFloat(expected), "\(window) pt window, \(inset) pt inset, setting \(String(describing: setting))")
        let square = Metrics.windowConcentricCornerRadius(windowCornerRadius: 0, edgeInset: inset, setting: nil)
        #expect(square == max(0, Metrics.standardWindowCornerRadius - CGFloat(inset)), "fullscreen keeps the windowed radius")
    }

    /// By default the curved main pane rounds from its tabs (Chrome's tab radius plus the pill's inset),
    /// at most the window's radius; `layout.paneCornerRadius` still sets it.
    @Test(arguments: [10.0, 16.0, 26.0])
    func theMainPaneRoundsFromItsTabs(window: Double) {
        let design = DesignSettings.shared
        let beforeDensity = design.densityTokens
        let beforeStyle = design.chromeStyle
        let beforePaneChrome = design.paneChrome
        defer {
            design.densityTokens = beforeDensity
            design.chromeStyle = beforeStyle
            design.setPaneChrome(beforePaneChrome)
        }
        load()
        let gutter = Metrics.mainPaneGutter
        #expect(gutter > 0, "the default card has a gutter")
        // Shell cards are concentric with the macOS window's drawn corner.
        #expect(Metrics.mainPaneCornerRadius(windowCornerRadius: CGFloat(window))
                == TabLayoutStyle.current.cardCornerRadius(windowCornerRadius: CGFloat(window)),
                "a \(window) pt window, \(gutter) pt gutter")
        load(radius: 12)
        #expect(Metrics.mainPaneCornerRadius(windowCornerRadius: CGFloat(window)) == min(12, CGFloat(window)), "the setting wins")
    }

    /// The tabs nest in that card: its radius less their inset, so the first pill, the card and the
    /// window share one center.
    @Test func theTabsNestInTheWindowConcentricCard() {
        let design = DesignSettings.shared
        let beforeDensity = design.densityTokens
        let beforeStyle = design.chromeStyle
        let beforePaneChrome = design.paneChrome
        defer {
            design.densityTokens = beforeDensity
            design.chromeStyle = beforeStyle
            design.setPaneChrome(beforePaneChrome)
        }
        load()
        let card = TabLayoutStyle.current.cardCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
        #expect(Metrics.tabStripCardRadius == card)
        #expect(Metrics.tabCornerRadius == card, "Shell tabs share the card's corner radius")
    }

    /// The default top row starts its strip under the window's rim (user 2026-11-19: "top padding is not equal to left
    /// padding for the tab"): the card's top is the rim, not the side gutter, so the one strip padding inside the strip is
    /// the whole gap above the tabs, as it is beside the first and under them, and the controls center on the pills' line.
    @Test func theTopRowStripStartsUnderTheWindowsRim() throws {
        let design = DesignSettings.shared
        let beforeDensity = design.densityTokens
        let beforeStyle = design.chromeStyle
        let beforePaneChrome = design.paneChrome
        defer {
            design.densityTokens = beforeDensity
            design.chromeStyle = beforeStyle
            design.setPaneChrome(beforePaneChrome)
        }
        load()
        #expect(TopRowLineLook.tunable.defaultValue == .concentric)
        let before = (design.tabBarPosition, design.titlebar)
        design.tabBarPosition = .top
        design.titlebar = .minimal
        defer { (design.tabBarPosition, design.titlebar) = before }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
        window.contentView = root
        let gutter = Metrics.mainPaneGutter
        let rim = WindowTitlebar.topRowRim(in: window)
        let top = WindowTitlebar.cardTopInset(of: root, minimal: true, gutter: gutter)
        #expect(top == rim, "the card is \(top) pt below the window's top, its rim is \(rim)")
        let line = try #require(WindowTitlebar.topRowLine(in: window, look: .concentric))
        // The pills keep the strip padding above them (from under the rim) as below them, and the controls center on them.
        let row = PaneChromeMetrics.current, scale = window.backingScaleFactor
        #expect(line.centerY == rim + row.tabGap(scale: scale) + row.tabHeight / 2,
                "the controls center on the pills, one strip padding under the window's rim")
    }
}
