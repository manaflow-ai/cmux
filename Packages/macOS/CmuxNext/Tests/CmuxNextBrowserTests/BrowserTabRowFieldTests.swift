import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A browser chrome's address field in the pane's tab row (``BrowserTabRowField``, `OmnibarPlacement`): the field
/// starts after Back, Forward and Reload on a browser tab and is 300 pt wide there, also with the keyboard. A row
/// with no page behind it (a New Tab page's, a terminal's) shows no buttons and starts its field where the first tab
/// did. The field stays in its own row where the tab row has no room for the buttons, the field and two whole tabs.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserTabRowFieldTests {
    /// The layout; nil puts it back.
    static func placement(_ value: OmnibarPlacement?) { DesignSettings.shared.browserAddressBarLayout = value ?? .separate }

    static func offer(width: CGFloat = 1000, leading: CGFloat = 5, dims: Bool = false) -> PaneTabRowFieldOffer {
        PaneTabRowFieldOffer(height: 41, tabTop: 5.5, tabHeight: Metrics.tabHeight, leading: leading, tabInset: 5, width: width,
                             trailingInset: 60, gap: 6, dims: dims)
    }

    /// The pane that offers its row.
    static let pane = NSObject()

    static let block = BrowserTabRowField.width
    /// Back, Forward and Reload with the gap to the field, where every tab's field sits in the tab row.
    static func group(_ window: NSWindow) -> CGFloat {
        let (scale, spacing) = (window.backingScaleFactor, OmnibarStyle.buttonSpacing(scale: window.backingScaleFactor))
        return 3 * (OmnibarStyle.buttonSize(scale: scale) + spacing) - spacing + OmnibarStyle.barMargin(scale: scale)
    }

    /// A chrome in a 1000 pt window, laid out once so its toolbar buttons have their width, without the keyboard.
    static func chrome(navigation: Bool, newTabRow: Bool = false) -> (BrowserChromeView, NSWindow) {
        let (chrome, window) = BrowserNavigationRowTests.chrome(navigation: navigation)
        chrome.hosted.rowField.isNewTabRow = newTabRow
        return (chrome, window)
    }

    @Test func theButtonsStartWhereTheFirstTabDidAndTheFieldAfterThem() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        chrome.addressBar.setBookmarkStar(.off)
        let (rest, restWindow) = Self.chrome(navigation: true)
        defer { restWindow.close() }
        let field = chrome.hosted.rowField
        let take = try #require(field.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        let (bar, group, start) = (chrome.addressBar, chrome.navigationGroup, 5 + Self.group(window))
        #expect(field.inRow && BrowserTabRowField.isInTabRow(bar))
        #expect(chrome.toolbarRowHeight == 41, "the chrome's row is the tab row")
        #expect(group.frame.minX == 5 && !group.isHidden, "the buttons start where the first tab did")
        #expect(abs(bar.frame.minX - start) < 0.5 && abs(bar.frame.width - Self.block) < 0.5, "then the field, 300 pt wide")
        #expect(!bar.frame.intersects(group.frame), "outside the field's fill")
        #expect(chrome.backButton.frame.width == rest.backButton.frame.width && chrome.reloadButton.frame.height == rest.reloadButton.frame.height, "the toolbar's own button size")
        #expect(abs(take.lead - (start + Self.block + 6 - 5)) < 0.5, "the strip starts so its first tab is one gap after the field")
        #expect(bar.pill.tabFillShare == 1, "the selected tab's fill")
        try #require(bar.bookmarkStarAnchor != nil, "the star is visible")
        #expect(abs(bar.badges.frame.maxX - (bar.bounds.maxX - OmnibarStyle.badgesTrailingInset)) < 0.5, "the star keeps the field's end")
        // Within a pixel: Compact's 4.5 pt gap lands on whole points in a 1x window (a fleet Mac's virtual display), half a
        // point off either way; in a 2x window it lands exactly.
        let pixel = 1 / max(window.backingScaleFactor, 1)
        #expect(abs(bar.field.alignmentRect(forFrame: bar.field.frame).maxX - (bar.badges.frame.minX - OmnibarStyle.fieldTrailingGap)) <= pixel / 2 + 0.001,
                "the address ends before the star")
        let trail = try #require(field.takeTabRowField(Self.offer(), from: Self.pane)?.trail)
        #expect(trail > 0 && chrome.toolbarButtons.frame.maxX == chrome.toolbar.bounds.maxX - 60 - OmnibarStyle.buttonSpacing(scale: window.backingScaleFactor),
                "the toolbar buttons end before the pane's own, and the tabs end before them")

        // Out of the row: the toolbar's own layout.
        _ = field.takeTabRowField(nil, from: Self.pane)
        chrome.layoutSubtreeIfNeeded()
        #expect(BrowserNavigationRowTests.rest(chrome) == BrowserNavigationRowTests.rest(rest), "back as a row that never left")
        #expect(chrome.backButton.frame == rest.backButton.frame && bar.chip.frame == rest.addressBar.chip.frame)
    }

    /// A row with no page behind it shows no Back, Forward or Reload (Lucas 2026-12-05: "add the arrows and reload
    /// back on real pages, just not on the new tab page"). In the tab row its field starts where the first tab did and
    /// takes the buttons' room too, so it ends where a browser tab's field does and the tabs start at one place.
    @Test func aRowWithNoPageStartsWithItsField() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (page, pageWindow) = Self.chrome(navigation: false, newTabRow: true)
        defer { pageWindow.close() }
        let (browser, browserWindow) = Self.chrome(navigation: true)
        defer { browserWindow.close() }
        let take = try #require(page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        let browserTake = try #require(browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        page.layoutSubtreeIfNeeded()
        browser.layoutSubtreeIfNeeded()
        let bar = page.addressBar
        #expect(page.navigationGroup.isHidden && !browser.navigationGroup.isHidden, "buttons on the browser tab only")
        #expect(abs(bar.frame.minX - 5) < 0.5, "the field starts where the first tab did")
        #expect(abs(bar.frame.width - Self.group(pageWindow) - Self.block) < 0.5, "it takes the buttons' room too")
        #expect(abs(bar.frame.maxX - browser.addressBar.frame.maxX) < 0.5 && take.lead == browserTake.lead, "it ends where a browser tab's field does: the tabs start at one place")

        // The separate layout: the page's field starts under the first tab's edge, a browser tab's after its buttons.
        Self.placement(.separate)
        _ = page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        _ = browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        page.layoutSubtreeIfNeeded()
        browser.layoutSubtreeIfNeeded()
        #expect(page.navigationGroup.isHidden && abs(bar.frame.minX - OmnibarStyle.fieldInset(scale: pageWindow.backingScaleFactor)) < 0.5)
        #expect(!browser.navigationGroup.isHidden && browser.addressBar.frame.minX > browser.navigationGroup.frame.maxX)
    }

    /// The field reads as a tab in both layouts (Lucas 2026-12-04: "icon alignment with the new tab icon"; "for
    /// separate ... the same height as the new tab and also the same font size"): a tab's height and title size, its
    /// icon the tab icon's side as far in as down, on a pixel row, its text one tab gap after the icon.
    @Test(arguments: [OmnibarPlacement.compact, .separate])
    func theFieldTakesTheTabsHeightTextAndIconColumn(layout: OmnibarPlacement) throws {
        Self.placement(layout)
        defer { Self.placement(nil) }
        #expect(OmnibarStyle.barHeight == Metrics.tabHeight && OmnibarStyle.font.pointSize == Typography.tabTitle.pointSize)
        let column = try #require(OmnibarStyle.tabColumn)
        let wantIcon = min(OmnibarMetrics.current.chipIconSize ?? Metrics.tabIconSize, OmnibarStyle.chipSize)
        #expect(column.icon == wantIcon && OmnibarStyle.iconSide == column.icon, "the chip icon's side")
        #expect(OmnibarStyle.chipLeading + column.plate == OmnibarStyle.iconInset(icon: column.icon),
                "the icon starts as far from the bar's side as from its top (Lawrence 2026-12-06), on pixels")
        #expect(abs(OmnibarStyle.textLeading + column.plate - PaneTabRowFieldRow.iconTitleGap) < 0.001, "the text starts one tab gap after the icon")
        let top = ((OmnibarStyle.barHeight - column.icon) / 2 + OmnibarStyle.chipCenterShift) * 2
        #expect(abs(top - top.rounded()) < 0.001, "the icon's top lies on a pixel of a 2x display, as a tab's")
    }

    /// The field keeps its width and its buttons with the keyboard, as Helium's (Lucas 2026-12-04): nothing in the
    /// tab row moves when the field opens.
    @Test func theFieldKeepsItsWidthWithTheKeyboard() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        let field = chrome.hosted.rowField
        let take = try #require(field.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        let (bar, group) = (chrome.addressBar.frame, chrome.navigationGroup.frame)
        var changes = 0
        field.onTabRowFieldChange = { changes += 1 }
        chrome.addressBar.controller.send(.focusGained(.programmatic))
        try #require(chrome.addressBar.isEditing)
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.addressBar.frame == bar && chrome.navigationGroup.frame == group && !chrome.navigationGroup.isHidden)
        #expect(changes == 0 && field.takeTabRowField(Self.offer(), from: Self.pane) == take, "the tabs stay")
    }

    /// The field ends at one place when a narrow toolbar hides Forward (`BrowserToolbarLayout`): the tabs do not move.
    @Test func theFieldEndsAtOnePlaceWhenForwardHides() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        let take = try #require(chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        let end = chrome.addressBar.frame.maxX
        chrome.forwardButton.isHidden = true
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.addressBar.frame.maxX == end && chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == take)
        #expect(chrome.addressBar.frame.minX < 5 + Self.group(window), "the field takes the button's room")
    }

    /// A switch between a New Tab page and a browser tab moves no tab in the row: the field ends at one place and the
    /// tabs end at one place. The buttons fade in or out while the field's leading edge slides (``OmnibarRowMorph``).
    @Test func aNewTabPageAndABrowserTabKeepTheTabsInPlaceInTheRow() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (page, pageWindow) = Self.chrome(navigation: false, newTabRow: true)
        defer { pageWindow.close() }
        let (browser, browserWindow) = Self.chrome(navigation: true)
        defer { browserWindow.close() }
        let pageTake = try #require(page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        let browserTake = try #require(browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        page.layoutSubtreeIfNeeded()
        browser.layoutSubtreeIfNeeded()
        #expect(!page.toolbarButtons.isHidden && !page.extensionSlot.isHidden && !browser.toolbarButtons.isHidden, "a New Tab page shows the toolbar buttons too")
        #expect(page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) && pageTake.lead == browserTake.lead)
        #expect(pageTake.trail > 0 && pageTake.trail == browserTake.trail, "the tabs end where a browser tab's do, with the buttons after them")
        #expect(page.addressBar.frame.maxX == browser.addressBar.frame.maxX, "the field ends at one place")
        #expect(page.navigationGroup.isHidden && !browser.navigationGroup.isHidden && browser.navigationGroup.frame.minX == page.addressBar.frame.minX,
                "the page's field starts where the browser tab's buttons do")

        // The browser tab's row starts as the page's row that showed, then moves to its own layout; no tab moves.
        let own = browser.addressBar.frame
        let morph = try #require(OmnibarRowMorph(from: page, to: browser))
        browser.layoutSubtreeIfNeeded()
        #expect(!browser.showsNavigation && browser.addressBar.frame == page.addressBar.frame)
        #expect(browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == browserTake, "the tabs stay")
        morph.run(in: browser)
        browser.layoutSubtreeIfNeeded()
        #expect(browser.showsNavigation && !browser.navigationGroup.isHidden && browser.addressBar.frame == own)
        #expect(browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == browserTake)

        // Back to the page, whose row left the tab row meanwhile: the pane's offer comes after the morph started,
        // and does not cut the buttons' fade.
        _ = page.hosted.rowField.takeTabRowField(nil, from: Self.pane)
        let back = try #require(OmnibarRowMorph(from: browser, to: page))
        back.run(in: page)
        _ = page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        #expect(!page.showsNavigation)
        if Motion.overlays.animatesMovement(in: pageWindow) {
            #expect(!page.navigationGroup.isHidden && page.navigationGroup.alphaValue == 0, "the group stays for its fade")
        } else {
            #expect(page.navigationGroup.isHidden, "no motion: the buttons go at once")
        }
    }

    /// A field that moves into the tab row under a pointer that does not move drops its hover (2026-12-04: a click on a
    /// tab left the field lit).
    @Test func aFieldThatMovesIntoTheRowUnderAStillPointerDropsItsHover() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: false, newTabRow: true)
        defer { PointerHover.setDebugPointer(nil, in: window); window.close() }
        chrome.layoutSubtreeIfNeeded()
        let bar = chrome.addressBar
        PointerHover.setDebugPointer(bar.convert(NSPoint(x: bar.bounds.maxX - 40, y: bar.bounds.midY), to: nil), in: window)
        try #require(bar.pill.debugHovering, "the pointer is over the toolbar's wide bar")
        _ = try #require(chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        #expect(!bar.pill.debugHovering, "the field left the pointer")
    }

    /// A tab's chrome that shows again comes with the layout it left with: its bar across the pane's top, under the tab
    /// row. The pointer on a tab there is not on the field, so the field never lights on the way to its place
    /// (2026-12-04: the fill flashed on a switch from a New Tab page to a browser tab).
    @Test func aFieldThatShowsAgainUnderAStillPointerNeverLights() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { PointerHover.setDebugPointer(nil, in: window); window.close() }
        chrome.layoutSubtreeIfNeeded()
        let bar = chrome.addressBar
        let pointer = bar.convert(NSPoint(x: bar.bounds.maxX - 40, y: bar.bounds.midY), to: nil)
        chrome.isHidden = true
        PointerHover.setDebugPointer(pointer, in: window)
        var changes = 0
        let then = bar.pill.onHoverChange
        bar.pill.onHoverChange = { changes += 1; then?($0) }
        chrome.isHidden = false
        _ = try #require(chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        #expect(changes == 0 && !bar.pill.debugHovering, "the field went to its place unlit")
        // A bar that shows again under the pointer, where it stays, lights once it is laid out.
        chrome.isHidden = true
        PointerHover.setDebugPointer(bar.convert(NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil), in: window)
        chrome.isHidden = false
        chrome.layoutSubtreeIfNeeded()
        #expect(bar.pill.debugHovering, "the pointer is over the field in the row")
    }

    @Test func aLongAddressFadesOverATabTitlesLengthInTheRow() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        let cell = try #require(chrome.addressBar.field.cell as? AddressFieldCell)
        #expect(cell.overflowFadeWidth == Metrics.space6, "the toolbar row's fade")
        _ = chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        #expect(cell.overflowFadeWidth == PaneTabRowFieldRow.titleFadeWidth && PaneTabRowFieldRow.titleFadeWidth == Metrics.space6 + Metrics.space2)
    }

    @Test func aRowTooNarrowForTheFieldAndTwoTabsKeepsTheFieldUnderIt() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (rest, restWindow) = Self.chrome(navigation: false)
        defer { restWindow.close() }
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let field = chrome.hosted.rowField
        #expect(field.takeTabRowField(Self.offer(), from: Self.pane) != nil)
        chrome.layoutSubtreeIfNeeded()
        let least = 5 + Self.group(window) + Self.block + 2 * Metrics.tabMaxWidth
        #expect(field.takeTabRowField(Self.offer(width: least), from: Self.pane) != nil, "room for the buttons, the field and two tabs")
        #expect(field.takeTabRowField(Self.offer(width: least - 1), from: Self.pane) == nil)
        #expect(!field.inRow && chrome.addressBar.pill.tabFillShare == 1, "under the tabs the bar keeps the selected tab's whole fill")
        #expect(BrowserNavigationRowTests.rest(chrome) == BrowserNavigationRowTests.rest(rest), "back as a row that never left")
        #expect(chrome.toolbarRowHeight == rest.toolbarRowHeight)
    }

    @Test func theSeparateLayoutKeepsEveryFieldInItsOwnRow() {
        let (tab, tabWindow) = Self.chrome(navigation: true)
        defer { tabWindow.close() }
        let (page, pageWindow) = Self.chrome(navigation: false, newTabRow: true)
        defer { pageWindow.close() }
        Self.placement(.separate)
        defer { Self.placement(nil) }
        #expect(tab.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == nil)
        #expect(page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane) == nil, "the default: no field in the tab row")
    }

    @Test func theFieldDimsWithTheTabsInAWindowThatIsNotMain() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        _ = chrome.hosted.rowField.takeTabRowField(Self.offer(dims: true), from: Self.pane)
        #expect(chrome.addressBar.pill.tabFillShare == PaneTabRowFieldRow.backgroundWindowFillShare)
        _ = chrome.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        #expect(chrome.addressBar.pill.tabFillShare == 1)
    }

    @Test func aPaneTheChromeLeftWithdrawsOnlyItsOwnOffer() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let (field, next) = (chrome.hosted.rowField, NSObject())
        _ = field.takeTabRowField(Self.offer(), from: Self.pane)
        _ = field.takeTabRowField(Self.offer(), from: next) // the chrome moved to another pane, which laid out first
        #expect(field.takeTabRowField(nil, from: Self.pane) == nil)
        #expect(field.inRow, "the field keeps the row of the pane that shows it")
        #expect(field.takeTabRowField(nil, from: next) == nil)
        #expect(!field.inRow)
    }

    @Test func aFieldAfterTheTrafficLightsKeepsTheGapToTheFirstTab() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        let take = try #require(chrome.hosted.rowField.takeTabRowField(Self.offer(leading: 80), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.navigationGroup.frame.minX == 80 && abs(chrome.addressBar.frame.minX - 80 - Self.group(window)) < 0.5)
        #expect(abs(take.lead + 5 - (80 + Self.group(window) + Self.block + 6)) < 0.5, "the strip's own gap before its first tab is part of the gap")
    }

    /// The bar's fill at rest is the selected tab's on a 1/255 alpha step (Lucas 2026-12-05: "make sure the omnibar
    /// is #212326, right now its #212327"): a layer keeps a fill's exact alpha (about 0.072), a drawn view rounds it
    /// to 18/255, so the bar's layer read one level over the vertical tab list's selected tab.
    @Test func theBarsFillIsOnAByteAlphaStep() throws {
        let exact = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.072)
        #expect(abs(exact.onByteAlpha.alphaComponent - 18.0 / 255) < 0.0001 && exact.onByteAlpha.redComponent == 1)
        Self.placement(.separate)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        chrome.layoutSubtreeIfNeeded()
        let fill = try #require(chrome.addressBar.pill.layer?.backgroundColor, "the bar at rest has a fill")
        let step = fill.alpha * 255
        #expect(fill.alpha > 0 && abs(step - step.rounded()) < 0.001, "the fill's alpha is \(fill.alpha): \(step) of 255")
    }

    /// The app's own rows: a New Tab page's row shows muted, disabled Back, Forward and Reload (matching a browser
    /// tab's layout with no shift and a bare transparent omnibar at rest), while a pane's own field (a terminal's or
    /// chat's) keeps navigation hidden and retains the active-tab pill fill.
    @Test func theAppsRowsWithNoPageShowMutedNavOnNewTabAndNoneOnPaneField() throws {
        Self.placement(.separate)
        defer { Self.placement(nil) }
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let page = NewTabOmnibarRow(key: "t1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        // Even before entering a window, New Tab styling is painted synchronously on init.
        #expect((page.chrome.addressBar.pill.layer?.backgroundColor?.alpha ?? 0) == 0, "bare New Tab pill before window attach")
        #expect(abs(page.chrome.backButton.alphaValue - 0.32) < 0.01 && abs(page.chrome.reloadButton.alphaValue - 0.40) < 0.01)

        let pageWindow = ToolbarButtonsStateTests.window(page)
        defer { PointerHover.setDebugPointer(nil, in: pageWindow); pageWindow.close() }
        PointerHover.setDebugPointer(NSPoint(x: -1, y: -1), in: pageWindow)
        page.layoutSubtreeIfNeeded()
        #expect(page.chrome.showsNavigation && !page.chrome.navigationGroup.isHidden)
        #expect(!page.chrome.backButton.isEnabled && !page.chrome.forwardButton.isEnabled && !page.chrome.reloadButton.isEnabled)
        // A New Tab row in a key window takes the keyboard (its field edits, on the editing fill): at rest is with the
        // keyboard elsewhere.
        pageWindow.makeFirstResponder(nil)
        page.layoutSubtreeIfNeeded()
        let pill = page.chrome.addressBar.pill
        #expect(pill.state == .idle, "the New Tab omnibar is at rest once the keyboard leaves it: \(pill.state)")
        let newTabFillAlpha = pill.layer?.backgroundColor?.alpha ?? 0
        #expect(newTabFillAlpha == 0, """
            the New Tab omnibar is bare and transparent at rest: state \(pill.state), look \(pill.look), new tab row \(pill.isInNewTabRow), \
            shell compact \(pill.isShellCompactTab), hovering \(pill.isHovering), fill \(String(describing: pill.layer?.backgroundColor))
            """)
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: pageWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(page.chrome.reloadButton.menu(for: click) == nil, "disabled Reload on New Tab opens no context menu")

        let (browser, window) = Self.chrome(navigation: true)
        defer { window.close() }
        #expect(browser.showsNavigation && !browser.navigationGroup.isHidden, "a browser tab's row shows them")
        #expect(browser.reloadButton.isEnabled, "a browser tab keeps reload enabled")
        #expect(OmnibarRowMorph(from: browser, to: page.chrome) == nil, "both rows show navigation, so switching does not shift")

        let own = NewTabOmnibarRow.paneField(key: "t2", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, open: { _, _ in }, focusPage: {})
        #expect(!own.chrome.showsNavigation && own.chrome.navigationGroup.isHidden)
        #expect((own.chrome.addressBar.pill.layer?.backgroundColor?.alpha ?? 0) > 0, "compact pane field keeps its pill fill")
    }

    /// Extreme `browser.omnibar.height` overrides never balloon `chipSize` or `starPlateSize` past the tab row cap.
    @Test func tallOmnibarHeightOverrideCapsChipAndStarPlates() {
        let overrides = OmnibarGlassAppearance()
        overrides.applySize(height: 56, fontSize: nil)
        OmnibarGlassAppearance.$scoped.withValue(overrides) {
            DensityTokens.$scoped.withValue(DensityPreset.cozy.tokens) {
                #expect(OmnibarStyle.barHeight == 56)
                #expect(OmnibarStyle.chipSize <= Metrics.tabHeight)
                #expect(OmnibarStyle.starPlateSize <= Metrics.tabHeight - 4)
                #expect(OmnibarStyle.chipLeading > 0 && OmnibarStyle.textLeading > 0)
            }
        }
    }
}
