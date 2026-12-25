import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import CmuxNextDesignTestSupport
import Testing

/// The flush corner (`chrome.cornerFlush`, Thunderdome r2 A): `flush`, no goo, by default, and the card's wedge on
/// the sidebar's side goes while the selected first tab rises from that corner.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct CornerFlushTests {
    /// Leo, 2026-11-13: "lawrence wanted no goo by default". The flush frame stays; goo is a Debug Settings choice.
    @Test func flushWithoutGooIsTheDefault() {
        #expect(CornerFlush.tunable.defaultValue == .flush)
        #expect(CornerFlush.tunable.defaultValue.feetRadius == 0)
        #expect(CornerFlush.goo.isOn)
        #expect(!CornerFlush.off.isOn)
        #expect(CornerFlush.flush.isOn && CornerFlush.tight.isOn)
    }

    /// The default density (Default, the `cozy` preset) over the shipped chrome style draws the flush
    /// corner, no goo; compact density and a chrome the flush corner does not fit (floating panes) keep the pill.
    @Test func theDefaultChromeDrawsTheFlushCorner() {
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle)
        defer { (design.densityTokens, design.chromeStyle) = before }
        design.densityTokens = DensityPreset.cozy.tokens
        for style in [ChromeStyle.shell, .connectedTabSheet] {
            design.chromeStyle = style
            #expect(CornerFlush.current == .flush, "\(style)")
        }
        design.chromeStyle = .flat
        #expect(CornerFlush.current == .off, "flat keeps edge-to-edge panes")
    }

    @Test func tightHasNoGapOnTheSidebarSide() {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        design.chromeStyle = .flat
        #expect(CornerFlush.tight.sidebarGap == 0)
        #expect(CornerFlush.flush.sidebarGap == CornerFlush.flush.gap)
        #expect(CornerFlush.off.sidebarGap == nil)
    }

    /// Both top wedges by default; the leading one (minX, where the first tab sits) goes under `squareLeading`.
    /// Tabs run from minX whichever side the sidebar is on, so there is no right-sidebar mirror: with the
    /// sidebar on the right the selected first tab's folder (no leading foot) used to land on the rounded
    /// wedge and end in a 12 pt shaded notch (Leo 2026-11-12, "all corners looking good").
    @Test func theLeadingWedgeGoesWhenTheFirstTabIsSelected() {
        let card = CGRect(x: 100, y: 0, width: 400, height: 300) // unflipped: the top is maxY
        let topLeft = CGPoint(x: 100.5, y: 299.5), topRight = CGPoint(x: 499.5, y: 299.5)
        let both = CornerFlushChrome.wedgePath(card: card, radius: 12, squareLeading: false)
        #expect(both.contains(topLeft) && both.contains(topRight))
        #expect(!both.contains(CGPoint(x: 300, y: 299.5)))
        let leading = CornerFlushChrome.wedgePath(card: card, radius: 12, squareLeading: true)
        #expect(!leading.contains(topLeft) && leading.contains(topRight))
    }

    /// The tab row's divider starts at the card's left edge under a squared leading corner and always stops
    /// short of the rounded trailing one.
    @Test func theDividerRunsFromTheSquaredLeadingCorner() {
        let card = CGRect(x: 100, y: 0, width: 400, height: 300)
        #expect(CornerFlushChrome.dividerLine(card: card, radius: 12, squareLeading: true) == CGRect(x: 100, y: 300, width: 388, height: 0))
        #expect(CornerFlushChrome.dividerLine(card: card, radius: 12, squareLeading: false) == CGRect(x: 112, y: 300, width: 376, height: 0))
    }

    /// A fullscreen window (no corner radius) keeps the windowed card: the titled window's radius less the
    /// frame's gap, at any interface scale and on either macOS window radius, so a fullscreen toggle reshapes
    /// no corner. It was a fixed 12 pt scaled, 6 pt windowed against 12 pt fullscreen on macOS 15.
    @Test func theFullscreenCardKeepsTheWindowedRadius() {
        let flush = CornerFlush.goo
        let windowed = max(0, Metrics.standardWindowCornerRadius - flush.gap)
        #expect(flush.cardRadius == windowed)
        #expect(Metrics.mainPaneCornerRadius(windowCornerRadius: 0) == Metrics.mainPaneCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
                || !CornerFlush.current.isOn)
    }

    /// The first tab squares the card's leading corner whichever side the sidebar is on (tabs run from minX).
    ///
    /// Since the window styles (#76900, Lucas 2026-12-07) the frame's shade alone draws around each pane's card: it
    /// cuts each card out as one rounded island (`MainPaneChromeShadeView.IslandCutout`), and the chrome's old wedge
    /// layer draws nothing. The selected first tab connects into the card only on Connected Tab Sheet
    /// (`TabLayoutStyle.connectsActiveTab`); Flat keeps edge-to-edge panes, so the corner is held there.
    @Test(arguments: [1.0, 2.0])
    func transparentCornersReceiveOneShade(scale: Double) throws {
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.cornerFlush, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone)
        defer { (design.densityTokens, design.chromeStyle, design.cornerFlush, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone) = before }
        design.densityTokens = DensityPreset.cozy.tokens
        design.chromeStyle = .connectedTabSheet
        design.cornerFlush = .flush
        design.tabBarPosition = .top
        design.titleAreaContrast = 1
        design.titleAreaTone = .subtleTone
        try #require(CornerFlush.isShellActive, "Connected Tab Sheet draws the shell")
        try #require(TabLayoutStyle.current.connectsActiveTab, "Connected Tab Sheet connects the selected tab")

        _ = NSApplication.shared
        let window = CornerWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 500),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        window.reportedScale = CGFloat(scale)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        window.contentView = root
        let content = NSView(frame: CGRect(x: 100, y: 40, width: 400, height: 320))
        content.wantsLayer = true
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: CGFloat(scale))
        let strip = CornerStrip(frame: CGRect(x: 0, y: content.bounds.height - stripHeight,
                                             width: content.bounds.width, height: stripHeight))
        let area = PaneContentAreaView(frame: CGRect(x: 0, y: 0, width: content.bounds.width,
                                                     height: content.bounds.height - stripHeight))
        content.addSubview(area)
        content.addSubview(strip)
        let shade = MainPaneChromeShadeView(frame: root.bounds)
        let chrome = CornerFlushChrome(frame: root.bounds)
        root.addSubview(shade)
        root.addSubview(content)
        chrome.apply(content: content, radius: 12, isDark: true, page: false, shade: shade, in: root)

        let ground = try #require(shade.layer?.sublayers?.first as? CAShapeLayer)
        let wedges = try #require(chrome.layer?.sublayers?.first as? CAShapeLayer)
        let top = content.frame.maxY - stripHeight
        let left = CGPoint(x: content.frame.minX + 0.5, y: top - 0.5)
        let right = CGPoint(x: content.frame.maxX - 0.5, y: top - 0.5)
        func shaded(_ point: CGPoint) -> Bool { ground.path?.contains(point, using: .evenOdd) == true }

        for leading in [false, true, false] {
            strip.selectsLeadingTab = leading
            #expect(CornerFlushChrome.stripDidChange(strip))
            #expect(wedges.path == nil, "the shade alone draws the corners: one shade, no wedge over it")
            // This strip reports no folder tab (`selectedFolderGeometry` nil), and the shade squares the card's corner only
            // around a folder tab (`CornerFlushChrome.islandPath`): the card's rounded corner keeps its shade either way,
            // and the content's clip (below) is what squares under the selected first tab.
            #expect(shaded(left), "leading \(leading): the card's rounded top-leading corner")
            #expect(shaded(right), "leading \(leading): the card's rounded top-trailing corner")
            #expect(shaded(CGPoint(x: content.frame.minX - 2, y: top - 0.5)), "leading \(leading): the frame beside the card")
            #expect(!shaded(CGPoint(x: content.frame.midX, y: top - 0.5)), "leading \(leading): the card's own top")
            let mask = try #require(area.layer?.mask)
            let path = CGPath(roundedRect: mask.frame, cornerWidth: mask.cornerRadius,
                              cornerHeight: mask.cornerRadius, transform: nil)
            let square = mask.maskedCorners != [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            #expect(square == leading, "leading \(leading): the content's clip squares its top-leading corner")
            #expect(!path.contains(area.convert(right, from: root)))
        }
        area.setFrameSize(content.bounds.size)
        #expect(area.layer?.mask == nil, "a page sharing the tab row keeps its tools visible")
        area.setFrameSize(CGSize(width: content.bounds.width, height: content.bounds.height - stripHeight))
        #expect(area.layer?.mask != nil, "switching back to a page under the row restores its clip")
        for tone in [TitleAreaTone.oneColor, .subtleTone] {
            design.titleAreaTone = tone
            chrome.apply(content: content, radius: 12, isDark: true, page: false, shade: shade, in: root)
            #expect(wedges.path == nil, "\(tone): no wedge over the shade")
        }
        strip.isHidden = true
        #expect(CornerFlushChrome.stripDidChange(strip))
        #expect(wedges.path == nil)
    }
}

/// Lawrence, 2026-11-13: "get rid of border between tabs and omnibar, at all density levels." The tab row's divider
/// leaves out a pane whose content starts with a toolbar row (a browser's omnibar), so its tabs and its omnibar read as
/// one surface, and still runs under a pane whose content starts right under its tabs (a terminal).
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct TabRowDividerOverToolbarTests {
    @Test(arguments: DensityPreset.allCases, [false, true])
    func noDividerBetweenTabsAndOmnibar(density: DensityPreset, isDark: Bool) throws {
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone)
        defer { (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone) = before }
        design.densityTokens = density.tokens
        design.chromeStyle = .flat
        design.tabBarPosition = .top
        design.titleAreaContrast = 1
        design.titleAreaTone = .oneColor // the default: the divider alone parts the tab row from the content
        // The line is opt-in since 2026-11-15 (`NoLineUnderTabsTests`): this test holds how it draws when on.
        let store = TunableStore.shared
        store.register([ChromeTunables.tabRowDivider.descriptor])
        if !store.isActive { store.activate(file: nil) }
        let savedLine = store.overrides[ChromeTunables.tabRowDivider.key] // `set` returns the new value, not the old
        store.set(ChromeTunables.tabRowDivider.key, .bool(true))
        defer { store.set(ChromeTunables.tabRowDivider.key, savedLine) }

        _ = NSApplication.shared
        let window = CornerWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 500),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        window.reportedScale = 2
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        window.contentView = root
        let content = NSView(frame: CGRect(x: 100, y: 40, width: 400, height: 320))
        content.wantsLayer = true
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: 2)
        // Two panes side by side: a browser (its omnibar under its tabs) and a terminal.
        var strips: [CornerStrip] = []
        for x in [0.0, 200.0] {
            let pane = NSView(frame: CGRect(x: x, y: 0, width: 200, height: content.bounds.height))
            let strip = CornerStrip(frame: CGRect(x: 0, y: pane.bounds.height - stripHeight, width: 200, height: stripHeight))
            pane.addSubview(PaneContentAreaView(frame: CGRect(x: 0, y: 0, width: 200, height: pane.bounds.height - stripHeight)))
            pane.addSubview(strip)
            content.addSubview(pane)
            strips.append(strip)
        }
        let (browser, terminal) = (strips[0], strips[1])
        browser.meetsToolbar = true
        let shade = MainPaneChromeShadeView(frame: root.bounds)
        let chrome = CornerFlushChrome(frame: root.bounds)
        root.addSubview(shade)
        root.addSubview(content)
        chrome.apply(content: content, radius: 12, isDark: isDark, page: false, shade: shade, in: root)
        for strip in strips { CornerFlushChrome.stripDidChange(strip) }

        // Every layer the window's chrome draws over the seam: the shade's ground and divider, the corner wedges.
        let layers = ((shade.layer?.sublayers ?? []) + (chrome.layer?.sublayers ?? [])).compactMap { $0 as? CAShapeLayer }
        let seam = content.frame.maxY - stripHeight + Metrics.lineWidth(Metrics.dividerThickness) / 2
        func drawn(at x: CGFloat) -> Bool {
            layers.contains { $0.path?.contains(CGPoint(x: x, y: seam), using: .evenOdd) == true && $0.fillColor?.alpha ?? 0 > 0 }
        }
        let browserMid = root.convert(browser.frame, from: browser.superview).midX
        let terminalMid = root.convert(terminal.frame, from: terminal.superview).midX
        #expect(!drawn(at: browserMid), "no line between the browser's tabs and its omnibar at \(density) \(isDark ? "dark" : "light")")
        if CornerFlush.current.isOn {
            #expect(drawn(at: terminalMid), "the terminal keeps the tab row's divider at \(density)")
        }
        // The browser's toolbar goes (a terminal shows in its pane): the divider runs under it again.
        browser.meetsToolbar = false
        CornerFlushChrome.stripDidChange(browser)
        if CornerFlush.current.isOn {
            #expect(drawn(at: browserMid), "a pane with no toolbar under its tabs keeps the divider at \(density)")
        }
    }
}

/// Lawrence, 2026-11-15: "we still have the line below tabs which is very bad." No tab row line by default: none under
/// a terminal's tabs, a browser's, a chat's or a Markdown page's, and none past the strips (under the docked Home's
/// header), at every density, light and dark, under either title area tone and any contrast.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct NoLineUnderTabsTests {
    @Test(arguments: DensityPreset.allCases, [false, true])
    func noLineUnderAnyTabStrip(density: DensityPreset, isDark: Bool) throws {
        let design = DesignSettings.shared
        let before = (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone)
        defer { (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titleAreaContrast, design.titleAreaTone) = before }
        design.densityTokens = density.tokens
        design.chromeStyle = .flat
        design.tabBarPosition = .top
        // The default, whatever an earlier test in this process left in the shared store.
        let store = TunableStore.shared
        let savedLine = store.overrides[ChromeTunables.tabRowDivider.key]
        store.set(ChromeTunables.tabRowDivider.key, nil)
        defer { store.set(ChromeTunables.tabRowDivider.key, savedLine) }

        _ = NSApplication.shared
        let window = CornerWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        window.reportedScale = 2
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView = root
        // A card with a strip-less column on its left (the docked Home's header), then a terminal pane and a browser pane.
        let content = NSView(frame: CGRect(x: 100, y: 40, width: 600, height: 320))
        content.wantsLayer = true
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: 2)
        var strips: [CornerStrip] = []
        for x in [200.0, 400.0] {
            let pane = NSView(frame: CGRect(x: x, y: 0, width: 200, height: content.bounds.height))
            let strip = CornerStrip(frame: CGRect(x: 0, y: pane.bounds.height - stripHeight, width: 200, height: stripHeight))
            pane.addSubview(PaneContentAreaView(frame: CGRect(x: 0, y: 0, width: 200, height: pane.bounds.height - stripHeight)))
            pane.addSubview(strip)
            content.addSubview(pane)
            strips.append(strip)
        }
        strips[1].meetsToolbar = true
        let shade = MainPaneChromeShadeView(frame: root.bounds)
        let chrome = CornerFlushChrome(frame: root.bounds)
        root.addSubview(shade)
        root.addSubview(content)
        let line = Metrics.lineWidth(Metrics.dividerThickness)
        let seam = content.frame.maxY - stripHeight + line / 2
        for tone in [TitleAreaTone.oneColor, .subtleTone] {
            for contrast in [0, 0.5, 1] as [CGFloat] {
                design.titleAreaTone = tone
                design.titleAreaContrast = contrast
                chrome.apply(content: content, radius: 12, isDark: isDark, page: false, shade: shade, in: root)
                for strip in strips { CornerFlushChrome.stripDidChange(strip) }
                #expect(Metrics.tabRowDividerStrength == 0, "\(tone) at contrast \(contrast)")
                // Only the divider layer may draw a hairline at the seam; the shade's ground is the tone, not a line.
                let dividers = (shade.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }.dropFirst()
                for x in stride(from: content.frame.minX + 14, to: content.frame.maxX - 14, by: 10) {
                    let drawn = dividers.contains { $0.path?.contains(CGPoint(x: x, y: seam), using: .evenOdd) == true
                        && ($0.fillColor?.alpha ?? 0) > 0 }
                    #expect(!drawn, "a line under the tabs at x \(x), \(density) \(isDark ? "dark" : "light"), \(tone) \(contrast)")
                }
            }
        }
    }
}

@MainActor private final class CornerWindow: NSWindow {
    var reportedScale: CGFloat = 1
    override var backingScaleFactor: CGFloat { reportedScale }
}

@MainActor private final class CornerStrip: NSView, TabStripCorner {
    var cornerFrameInWindow: CGRect { convert(bounds, to: nil) }
    var selectsLeadingTab = false
    var meetsToolbar = false
    func setRunsIntoCard(_ runs: Bool) {}
    func setTonedInCard(_ toned: Bool) {}
    func selectedFolderPath(in target: CALayer) -> CGPath? { nil }
}

/// The goo value's fillets: only `flush-goo` draws them.
@MainActor @Suite(.designSettingsHeld, .closesItsWindows) struct CornerFlushGooTests {
    @Test func onlyGooHasFeet() {
        #expect(CornerFlush.goo.feetRadius > 0)
        for value in [CornerFlush.off, .flush, .tight] { #expect(value.feetRadius == 0) }
    }
}
