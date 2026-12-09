import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// The user, 2026-12-07, on a Studio Display: "in fullscreen top left alignment looks bad". In full screen the window
/// shows no traffic lights, and the top row's line (`TopRowLine`) was keyed to them (#37619): with none, the toolbar band
/// (sidebar toggle, Back, Forward) and the sidebar's + sat on the row's middle, and the main pane's card took the gutter
/// on top, so the top row's tab pills sat 6 pt under the band. The top row is still there in full screen: one line for
/// the band, the + and the pills, windowed and in full screen, with the sidebar shown or hidden, at every density, with
/// the flush corner and without it. Full screen moves the row only by the window's lit rim, which it no longer has.
///
/// AppKit's full screen needs a real Space (`FullScreenTransitionTests`): the window here reports `.fullScreen` in its
/// style mask and, as a full screen window does, a `contentLayoutRect` that is its whole content (no titlebar band),
/// which is what the top row reads (`WindowTitlebar.trafficLightsFrame`, `Metrics.windowEdgeInset`, `isInTopRow`).
/// `scripts/cmux-next/fullscreen-transition.py` checks the same line in a tagged app's real full screen.
@MainActor @Suite(.serialized, .closesItsWindows) struct FullScreenTopRowLineTests {
    /// A 2x window that reports full screen without entering it.
    final class FullScreenStandIn: NSWindow {
        var reportsFullScreen = false
        override var backingScaleFactor: CGFloat { 2 }
        override var styleMask: NSWindow.StyleMask {
            get { reportsFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
        override var contentLayoutRect: NSRect {
            guard reportsFullScreen, let content = contentView else { return super.contentLayoutRect }
            return content.convert(content.bounds, to: nil)
        }
    }

    struct Row: CustomStringConvertible {
        var band: CGFloat, plus: CGFloat?, pill: CGFloat, paneButton: CGFloat, line: CGFloat?
        var description: String {
            "band \(band) plus \(plus.map { "\($0)" } ?? "-") pill \(pill) pane button \(paneButton) line \(line.map { "\($0)" } ?? "nil")"
        }
    }

    /// The top row's centers below the window's top edge, in a fresh window.
    func topRow(fullScreen: Bool, sidebarHidden: Bool) throws -> Row {
        _ = NSApplication.shared
        let model = SidebarModel()
        if sidebarHidden { model.presentation = .hidden }
        let root = WindowRootView(sidebar: SidebarContainerView(model: model))
        let window = FullScreenStandIn(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                                       styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                       backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.reportsFullScreen = fullScreen
        window.contentView = root
        root.sidebar.isHidden = sidebarHidden
        root.sidebarHidden = sidebarHidden
        settle(root)
        // A pane's tab strip and its trailing buttons at the main pane card's top, as the top row's pane has them.
        let tabs = [TabItem(id: TabID("a"), title: "A"), TabItem(id: TabID("b"), title: "B")]
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: tabs[0].id))
        let host = root.contentHost, height = Metrics.tabStripHeight, buttons: CGFloat = 120
        let y = host.isFlipped ? 0 : host.bounds.maxY - height, pin: NSView.AutoresizingMask = host.isFlipped ? .maxYMargin : .minYMargin
        strip.frame = NSRect(x: 0, y: y, width: host.bounds.width - buttons, height: height)
        strip.autoresizingMask = [.width, pin]
        let toolbar = PaneToolbarView(frame: NSRect(x: host.bounds.width - buttons, y: y, width: buttons, height: height))
        toolbar.autoresizingMask = [.minXMargin, pin]
        toolbar.strip = strip
        host.addSubview(strip)
        host.addSubview(toolbar)
        settle(root)
        let top = root.bounds.maxY
        let pill = strip.convert(try #require(strip.firstTabPillFrame, "no tab pill"), to: nil)
        let band = root.toolbarBand.convert(root.toolbarBand.bounds, to: nil)
        let plus = root.sidebar.sidebarView.newButton
        let zoom = toolbar.zoomButton.convert(toolbar.zoomButton.bounds, to: nil)
        return Row(band: top - band.midY, plus: sidebarHidden ? nil : top - plus.convert(plus.bounds, to: nil).midY,
                   pill: top - pill.midY, paneButton: top - zoom.midY, line: WindowTitlebar.topRowLine(in: window)?.centerY)
    }

    func settle(_ root: WindowRootView) {
        for _ in 0..<2 {
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
        }
    }

    /// Minimal titlebar, tabs on top, the line `look`; the flush corner pinned off or left to its default.
    func with(density: DensityPreset, look line: TopRowLineLook = .concentric, cornerFlushOff: Bool, _ body: () throws -> Void) rethrows {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.titlebar, design.tabBarPosition)
        TunableStore.shared.register(DesignTunables.all)
        if !TunableStore.shared.isActive { TunableStore.shared.activate(file: nil) }
        let key = TopRowLineLook.tunable.key, look = TunableStore.shared.override(key)
        TunableStore.shared.set(key, line.tunableValue)
        MainPaneGutterSuites.pinsCornerFlushOff(cornerFlushOff)
        defer {
            MainPaneGutterSuites.pinsCornerFlushOff(false)
            TunableStore.shared.set(key, look)
            (design.densityTokens, design.titlebar, design.tabBarPosition) = saved
        }
        design.densityTokens = density.tokens
        design.titlebar = .minimal
        design.tabBarPosition = .top
        try body()
    }

    @Test(arguments: [true, false])
    func theTopRowSharesOneLineInFullScreenAsInAWindow(cornerFlushOff: Bool) throws {
        for density in DensityPreset.allCases {
            try with(density: density, cornerFlushOff: cornerFlushOff) {
                for sidebarHidden in [false, true] {
                    let windowed = try topRow(fullScreen: false, sidebarHidden: sidebarHidden)
                    let full = try topRow(fullScreen: true, sidebarHidden: sidebarHidden)
                    let label = "\(density) flush \(!cornerFlushOff) sidebar \(sidebarHidden ? "hidden" : "shown")"
                    print("FULLSCREEN-TOP-ROW|\(label)|windowed \(windowed)|full \(full)")
                    for (mode, row) in [("windowed", windowed), ("full screen", full)] {
                        #expect(row.line != nil, "\(label), \(mode): the top row has no line")
                        #expect(abs(row.band - row.pill) <= 0.5, "\(label), \(mode): the toolbar band is off the tabs' line: \(row)")
                        if let plus = row.plus {
                            #expect(abs(plus - row.pill) <= 0.5, "\(label), \(mode): the sidebar's + is off the tabs' line: \(row)")
                        }
                        #expect(abs(row.paneButton - row.pill) <= 0.5, "\(label), \(mode): the pane's buttons are off the tabs' line: \(row)")
                    }
                    // Full screen has no lit rim along the top: the row moves up by it, never down by the gutter.
                    let rim = PaneTabRowRim.height
                    #expect(abs(full.pill - (windowed.pill - rim)) <= 0.5,
                            "\(label): the full screen tabs sit at \(full.pill), the window's at \(windowed.pill) less its \(rim) pt rim")
                }
            }
        }
    }

    /// A Debug line other than the default (`chrome.topRowLine` = lights: the card moves to bring the pills onto the
    /// lights' line): in full screen the row keeps one line too, the pane's buttons included.
    @Test func theLightsLineAlsoHoldsInFullScreen() throws {
        for density in DensityPreset.allCases {
            try with(density: density, look: .lights, cornerFlushOff: true) {
                for fullScreen in [false, true] {
                    let row = try topRow(fullScreen: fullScreen, sidebarHidden: false)
                    let label = "\(density) lights line, \(fullScreen ? "full screen" : "windowed")"
                    print("FULLSCREEN-TOP-ROW|\(label)|\(row)")
                    #expect(row.line != nil, "\(label): the top row has no line")
                    for (name, center) in [("toolbar band", row.band), ("sidebar's +", row.plus ?? row.pill), ("pane's buttons", row.paneButton)] {
                        #expect(abs(center - row.pill) <= 0.5, "\(label): the \(name) is off the tabs' line: \(row)")
                    }
                }
            }
        }
    }
}
