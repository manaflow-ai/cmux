import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// The omnibar follows density and `browser.omnibar.height` / `fontSize`
/// (https://github.com/manaflow-ai/cmux/issues/28734). The bar chrome draws is a tab tall with the tab title's size,
/// in both address bar layouts (`OmnibarMetrics.current`, Lucas 2026-12-04). The pure metrics keep the density's own
/// omnibar row. An override beats density and is clamped, and at every density and override the bar's text, chip,
/// star, toolbar buttons and suggestion rows stay inside their bounds.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarDensityTests {
    // MARK: Tokens

    /// Fractional sizes round to whole points, so the bar stays on the pixel grid.
    @Test func overridesRoundToWholePoints() {
        let metrics = OmnibarMetrics(tokens: .compact, height: 30.4, fontSize: 15.6)
        #expect(metrics.barHeight == 30 && metrics.fontSize == 16)
    }

    /// The glyph a suggestion row and the chip draw (`iconRowSize`, about 1.2 times the point size)
    /// keeps 2 pt inside the chip even in the shortest bar.
    @Test func theChipGlyphFitsTheShortestBar() {
        for height in stride(from: 20.0, through: 34, by: 1) {
            let metrics = OmnibarMetrics(tokens: .compact, height: height, fontSize: 10)
            // `CGFloat.iconRowSize`: 1.2 times the point size, never under 12.
            let glyph = max(12, (1.2 * metrics.iconPointSize).rounded())
            let chip = metrics.barHeight - 4
            #expect(glyph <= chip - 4, "a \(glyph) pt glyph in the \(chip) pt chip of a \(metrics.barHeight) pt bar")
        }
    }

    /// The toolbar glyph whose ink box is `side` (the pack's ink is 0.6 of the glyph).
    private static func glyph(inking side: CGFloat) -> CGFloat { side / DensityTokens.toolbarGlyphInkRatio }

    @Test(arguments: DensityPreset.allCases)
    func builtInsScaleDefaultsOmnibar(preset: DensityPreset) {
        // Default's reference: Helium's 28 pt bar and buttons over Compact's 0.9, the 14 pt chip glyph, Helium's glyphs and 18 pt trailing icons.
        // Each density scales it by its omnibar factor, Compact's at Default.
        let metrics = OmnibarMetrics(tokens: preset.tokens)
        let t = CGFloat(preset.omnibarScaleFactor)
        for (size, base) in [(metrics.iconPointSize, 14),
                             (metrics.toolbarIconSize, CGFloat(14 / 0.9 / 0.617)), (metrics.trailingIconSize, 18)] as [(CGFloat, CGFloat)] {
            #expect(size == (base * t * 2).rounded() / 2, "\(preset)")
        }
        // The bar and buttons: Helium's 28 pt at Compact, Chrome's 34 bar at Default (Lucas 2026-11-17) with Compact's
        // 28 pt buttons (Lucas 2026-11-18: Compact's padding).
        let bar: CGFloat = preset == .cozy ? 34 : (28 / 0.9 * t * 2).rounded() / 2
        #expect(metrics.barHeight == bar && metrics.buttonSize == (preset == .cozy ? 28 : bar), "\(preset)")
        let font = preset == .cozy ? CGFloat((11 - 0.31) / 0.70459) : CGFloat((10 - 0.31) / 0.70459 / 0.9) * t
        #expect(abs(metrics.fontSize - font) < 0.000_001, "\(preset): the omnibar font is \(metrics.fontSize), want \(font)")
    }

    /// Lucas 2026-11-17: Default's omnibar is Compact's, every size the bar draws, on Chrome's 34 pt bar with 11 pt
    /// capitals; its toolbar buttons are Compact's 28 pt (Lucas 2026-11-18: Compact's padding).
    @Test func defaultsOmnibarIsCompacts() {
        var compact = OmnibarMetrics(tokens: DensityPreset.compact.tokens)
        compact.barHeight = 34
        compact.fontSize = CGFloat((11 - 0.31) / 0.70459)
        // Its star is 16 pt of ink on a 28 pt side, on a 28 pt plate: Compact's padding (Lucas 2026-11-18).
        compact.starIconSize = 28
        compact.starPlateSize = 28
        #expect(OmnibarMetrics(tokens: DensityPreset.cozy.tokens) == compact)
    }

    @Test func levelOneIsTheComfortableRow() {
        let comfortable = OmnibarMetrics(tokens: DensityTokens(id: "comfortable", name: "Comfortable", level: 1))
        #expect(comfortable.barHeight == 32 && comfortable.buttonSize == 32)
        // The URL is the body text (13 at level 1); the glyphs ink a point under the 14 pt small icon.
        #expect(comfortable.fontSize == 13)
        #expect(comfortable.iconPointSize == 15 && comfortable.toolbarIconSize == Self.glyph(inking: 13) && comfortable.trailingIconSize == 20)
    }

    /// The chrome row the caller passes (the sidebar's, with its density's and text size's extra
    /// height) sizes the bar and the buttons, and the text fits a short one.
    @Test func theBarTakesTheChromeRow() {
        let roomy = OmnibarMetrics(tokens: .compact, rowHeight: 28)
        #expect(roomy.barHeight == 28 && roomy.buttonSize == 28 && roomy.fontSize == OmnibarMetrics(tokens: .compact).fontSize)
        let short = OmnibarMetrics(tokens: .compact, rowHeight: 20)
        #expect(short.barHeight == OmnibarMetrics.minimumBarHeight(fontSize: short.fontSize) && short.buttonSize == 20)
        #expect(short.barHeight >= OmnibarMetrics.minimumBarHeight(fontSize: short.fontSize), "\(short)")
    }

    /// Ultra-compact is tighter than Compact's 28 pt, Spacious roomier, and every size grows with the density.
    @Test func everyDensitySitsOnOneLine() {
        let all = DensityPreset.allCases.map { OmnibarMetrics(tokens: $0.tokens) }
        #expect(all.first!.barHeight < 28, "Ultra-compact is \(all.first!.barHeight) pt")
        for (denser, roomier) in zip(all, all.dropFirst()) {
            #expect(denser.barHeight <= roomier.barHeight && denser.fontSize <= roomier.fontSize && denser.buttonSize <= roomier.buttonSize)
        }
        for metrics in all {
            #expect(metrics.barHeight >= OmnibarMetrics.minimumBarHeight(fontSize: metrics.fontSize), "\(metrics)")
        }
    }

    /// A custom density's `fontSize` scales the bar's text with the rest of the chrome.
    @Test func aCustomDensityFontSizeScalesTheBarText() {
        let large = DensityTokens(id: "large", name: "Large", fontSize: 16)
        #expect(OmnibarMetrics(tokens: large).fontSize > OmnibarMetrics(tokens: .compact).fontSize)
    }

    // MARK: Overrides

    @Test func currentTextFollowsInterfaceSizeWhilePureMetricsKeepTheirReferenceSize() {
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        OmnibarGlassAppearance.$scoped.withValue(OmnibarGlassAppearance()) {
            DensityTokens.$scoped.withValue(.compact) {
                design.setOverride(.chromeFontSize, nil)
                let original = OmnibarMetrics.current
                let reference = OmnibarMetrics(tokens: .compact)
                design.setOverride(.chromeFontSize, 16)
                let enlarged = OmnibarMetrics.current
                // The tab title's font, a real font's size (hundredths of a point).
                #expect(abs(enlarged.fontSize - original.fontSize * Typography.userScale) < 0.01)
                #expect(enlarged.barHeight >= OmnibarMetrics.minimumBarHeight(fontSize: enlarged.fontSize))
                // The pure metrics ignore Interface Size: the density's own URL text, not the tab title's size that
                // `current` draws since the bar became a tab (#74486), so they are compared with themselves.
                #expect(OmnibarMetrics(tokens: .compact) == reference)
                design.setOverride(.chromeFontSize, nil)
                #expect(OmnibarMetrics.current == original)
            }
        }
    }

    @Test func overridesBeatDensity() {
        let metrics = OmnibarMetrics(tokens: DensityTokens(id: "comfortable", name: "Comfortable", level: 1), height: 30, fontSize: 13)
        #expect(metrics.barHeight == 30)
        #expect(metrics.fontSize == 13)
        // The buttons keep the density's size.
        #expect(metrics.buttonSize == 32)
    }

    @Test func overridesAreClampedIntoTheirRanges() {
        let huge = OmnibarMetrics(tokens: .compact, height: 500, fontSize: 99)
        #expect(huge.barHeight == CGFloat(OmnibarMetrics.heightRange.upperBound))
        #expect(huge.fontSize == CGFloat(OmnibarMetrics.fontSizeRange.upperBound))
        let tiny = OmnibarMetrics(tokens: .compact, height: 1, fontSize: 1)
        #expect(tiny.fontSize == CGFloat(OmnibarMetrics.fontSizeRange.lowerBound))
        #expect(tiny.barHeight >= CGFloat(OmnibarMetrics.heightRange.lowerBound))
        let notANumber = OmnibarMetrics(tokens: .compact, height: .nan, fontSize: .infinity)
        #expect(notANumber == OmnibarMetrics(tokens: .compact))
    }

    /// A short bar with large text grows to fit the text instead of cutting it.
    @Test func theBarGrowsToFitItsText() {
        let metrics = OmnibarMetrics(tokens: .compact, height: 20, fontSize: 24)
        #expect(metrics.barHeight == OmnibarMetrics.minimumBarHeight(fontSize: 24))
        #expect(metrics.iconPointSize <= metrics.barHeight - 8)
        #expect(metrics.trailingIconSize <= metrics.barHeight - 6)
    }

    // MARK: Layout

    private struct Chrome {
        let window: NSWindow
        let chrome: BrowserChromeView
        let page: WebKitTab

        init(width: CGFloat = 900) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            page = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()).makeWebKitTab()
            chrome = BrowserChromeView(tab: page)
            chrome.frame = window.contentLayoutRect
            window.contentView = chrome
            window.orderFrontRegardless()
            chrome.layoutSubtreeIfNeeded()
        }

        func rect(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }

        func tearDown() {
            chrome.addressBar.dismissRows()
            chrome.closePopupPanels()
            window.orderOut(nil)
            window.close()
            page.close()
        }
    }

    private static func inside(_ inner: NSRect, _ outer: NSRect) -> Bool {
        inner.minX >= outer.minX - 0.5 && inner.maxX <= outer.maxX + 0.5 && inner.minY >= outer.minY - 0.5 && inner.maxY <= outer.maxY + 0.5
    }

    /// The cases the layout test runs: every built-in density, and overrides that push the text
    /// against the bar (large text in a short bar, a tall bar with small text).
    nonisolated static let cases: [(preset: DensityPreset, height: Double?, fontSize: Double?)] =
        DensityPreset.allCases.map { ($0, nil, nil) }
            + [(.compact, 20, 24), (.compact, 20, 10), (.comfortable, 56, 10), (.ultraCompact, nil, 24), (.comfortable, 30.4, 15.6)]

    /// Long URL, "Not secure" chip, star, toolbar buttons and suggestion rows: each stays inside the
    /// bar or the toolbar row, the field is tall enough for its text, and nothing overlaps.
    @Test(arguments: cases.indices)
    func nothingClipsOrOverlaps(index: Int) throws {
        let (preset, height, fontSize) = Self.cases[index]
        // Back and Reload show here (a debug switch, off by default): the row keeps them beside the bar.
        // A scoped appearance: the app-wide `shared` (and every other suite) is never touched.
        let overrides = OmnibarGlassAppearance()
        overrides.applySize(height: height, fontSize: fontSize)
        try OmnibarGlassAppearance.$scoped.withValue(overrides) { try DensityTokens.$scoped.withValue(preset.tokens) {
            let view = Chrome()
            defer { view.tearDown() }
            let bar = view.chrome.addressBar
            let long = "https://example.com/" + String(repeating: "a-very-long-path-segment/", count: 40) + "?q=" + String(repeating: "x", count: 200)
            bar.update(url: URL(string: long), security: .insecure)
            bar.setBookmarkStar(.off)
            view.chrome.layoutSubtreeIfNeeded()
            bar.layoutSubtreeIfNeeded()
            let expected = OmnibarMetrics.current
            let label = "\(preset) height \(String(describing: height)) font \(String(describing: fontSize))"

            let barRect = view.rect(bar), toolbar = view.rect(view.chrome.toolbar), page = view.rect(view.chrome.contentContainer)
            // On the window's pixels: a 1x display draws whole points (a half-point bar drew a point short there before).
            let scale = view.window.backingScaleFactor
            #expect(barRect.height == ((expected.barHeight) * scale).rounded() / scale, "\(label): the bar is \(barRect.height) pt at \(scale)x")
            #expect(Self.inside(barRect, toolbar), "\(label): the bar \(barRect) runs out of the toolbar \(toolbar)")
            #expect(page.maxY <= toolbar.minY + 0.5, "\(label): the page overlaps the toolbar")
            #expect(abs((bar.field.font?.pointSize ?? 0) - expected.fontSize) < 0.01, "\(label)")

            let field = view.rect(bar.field), chip = view.rect(bar.chip), star = view.rect(bar.starButton)
            #expect(Self.inside(field, barRect), "\(label): the field \(field) leaves the bar \(barRect)")
            let font = try #require(bar.field.font)
            // Nothing squeezes the field below the height its text asks for, and a full line of the
            // font (ascender to descender) fits in the bar around the field's center.
            #expect(field.height >= bar.field.intrinsicContentSize.height, "\(label): the field \(field.height) pt is squeezed")
            #expect(font.ascender - font.descender <= barRect.height - 2 * (field.midY - barRect.midY).magnitude,
                    "\(label): a \(font.pointSize) pt line does not fit the \(barRect.height) pt bar")
            #expect(Self.inside(chip, barRect), "\(label): the chip \(chip) leaves the bar")
            #expect(chip.maxX <= field.minX + 0.5, "\(label): the chip overlaps the URL")
            #expect(!bar.starButton.isHidden, "\(label): the star shows for a bookmarkable page")
            #expect(Self.inside(star, barRect), "\(label): the star \(star) leaves the bar")
            #expect(field.maxX <= star.minX + 0.5, "\(label): the URL runs under the star")
            for button in [view.chrome.backButton, view.chrome.reloadButton] {
                let frame = view.rect(button)
                let side = ((expected.buttonSize) * scale).rounded() / scale
                #expect(frame.width == side && frame.height == side, "\(label): a button is \(frame.size), want \(side)")
                #expect(Self.inside(frame, toolbar), "\(label): a toolbar button \(frame) leaves the toolbar \(toolbar)")
                #expect(frame.maxX <= barRect.minX + 0.5, "\(label): a button overlaps the bar")
            }

            // Editing: focus keeps the same geometry.
            bar.focus()
            view.chrome.layoutSubtreeIfNeeded()
            #expect(view.rect(bar) == barRect, "\(label): editing moves the bar")

            // The suggestion card: each row is the density's row (the bar's height, or its own `omnibarPopupRowHeight`),
            // its text and glyph inside it.
            let suggestion = BrowserSuggestion(kind: .history, title: "A suggestion title " + String(repeating: "long ", count: 30),
                                               detail: "detail", url: URL(string: "https://example.com/")!, score: 1)
            bar.showRows([suggestion, suggestion], highlighted: 0)
            let card = try #require(bar.debugCard)
            #expect(card.isFlushUnderBar, "\(label)")
            for row in bar.panel.rowViews {
                row.layoutSubtreeIfNeeded()
                #expect(row.bounds.height == OmnibarStyle.rowHeight && OmnibarStyle.rowHeight >= expected.barHeight,
                        "\(label): a row is \(row.bounds.height) pt")
                #expect(Self.inside(row.label.frame, row.bounds), "\(label): a row's text \(row.label.frame) leaves \(row.bounds)")
                #expect(Self.inside(row.icon.frame, row.bounds), "\(label): a row's glyph leaves the row")
            }
            let rows = bar.panel.rowViews.map { $0.convert($0.bounds, to: nil) }
            for (upper, lower) in zip(rows, rows.dropFirst()) {
                #expect(lower.maxY <= upper.minY + 0.5, "\(label): suggestion rows overlap")
            }
        } }
    }

    /// A change of `browser.omnibar.*` sizes applies to an open chrome live, and back.
    /// The scoped appearance reaches the views' re-apply loops (they re-arm in tasks started in
    /// the scope), so the change below is seen only by this test's chrome.
    @Test func sizeChangesApplyLive() async {
        let overrides = OmnibarGlassAppearance()
        await OmnibarGlassAppearance.$scoped.withValue(overrides) { await DensityTokens.$scoped.withValue(.compact) {
            await Self.liveChange(overrides)
        } }
    }

    private static func liveChange(_ overrides: OmnibarGlassAppearance) async {
        let view = Chrome()
        defer { view.tearDown() }
        let bar = view.chrome.addressBar
        #expect(view.rect(bar).height == OmnibarMetrics.current.barHeight)
        overrides.applySize(height: 40, fontSize: 18)
        await Self.settle()
        view.chrome.layoutSubtreeIfNeeded()
        #expect(view.rect(bar).height == 40)
        #expect(bar.field.font?.pointSize == 18)
        #expect(view.chrome.currentToolbarHeight == OmnibarStyle.toolbarHeight(scale: view.window.backingScaleFactor))
        #expect(view.rect(view.chrome.toolbar).height == view.chrome.currentToolbarHeight)

        overrides.applySize(height: nil, fontSize: nil)
        await Self.settle()
        view.chrome.layoutSubtreeIfNeeded()
        #expect(view.rect(bar).height == OmnibarMetrics.current.barHeight)
        #expect(abs((bar.field.font?.pointSize ?? 0) - OmnibarMetrics.current.fontSize) < 0.01)
    }

    /// Lets the binding's observation re-apply (it re-arms on the next main-actor turn).
    private static func settle() async {
        for _ in 0..<4 { await Task.yield() }
    }
}
