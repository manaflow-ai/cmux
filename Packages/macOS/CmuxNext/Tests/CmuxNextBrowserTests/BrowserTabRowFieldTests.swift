import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A browser chrome's address field in the pane's tab row (``BrowserTabRowField``, `OmnibarPlacement`): the field
/// starts where the first tab did, or after Back, Forward and Reload where the debug switch shows them
/// (``OmnibarNavigationButtons``), is 300 pt wide, also with the keyboard, and stays in its own row where the tab row
/// has no room for the buttons, the field and two whole tabs.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserTabRowFieldTests {
    /// The layout. These cases show Back, Forward and Reload (the debug switch on) unless `navigation` is false; nil
    /// puts the layout and the switch back.
    static func placement(_ value: OmnibarPlacement?, navigation: Bool = true) {
        DesignSettings.shared.browserAddressBarLayout = value ?? .separate
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register([OmnibarNavigationButtons.setting.descriptor])
        TunableStore.shared.set(OmnibarNavigationButtons.setting.key, value != nil && navigation ? .bool(true) : nil)
    }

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

    /// A page that can be bookmarked shows the star (the mock tab's page shows none).
    static func showStar(_ chrome: BrowserChromeView) {
        chrome.addressBar.starButton.isHidden = false
        chrome.addressBar.updateBadgeSpace()
    }

    @Test func theButtonsStartWhereTheFirstTabDidAndTheFieldAfterThem() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        Self.showStar(chrome)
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
        #expect(abs(bar.badges.frame.maxX - (bar.bounds.maxX - OmnibarStyle.badgesTrailingInset)) < 0.5, "the star keeps the field's end")
        #expect(abs(bar.field.alignmentRect(forFrame: bar.field.frame).maxX - (bar.badges.frame.minX - OmnibarStyle.fieldTrailingGap)) < 0.5, "the address ends before the star")
        let trail = try #require(field.takeTabRowField(Self.offer(), from: Self.pane)?.trail)
        #expect(trail > 0 && chrome.toolbarButtons.frame.maxX == chrome.toolbar.bounds.maxX - 60 - OmnibarStyle.buttonSpacing(scale: window.backingScaleFactor),
                "the toolbar buttons end before the pane's own, and the tabs end before them")

        // Out of the row: the toolbar's own layout.
        _ = field.takeTabRowField(nil, from: Self.pane)
        chrome.layoutSubtreeIfNeeded()
        #expect(BrowserNavigationRowTests.rest(chrome) == BrowserNavigationRowTests.rest(rest), "back as a row that never left")
        #expect(chrome.backButton.frame == rest.backButton.frame && bar.chip.frame == rest.addressBar.chip.frame)
    }

    /// Back, Forward and Reload are a debug switch, off by default in both layouts (Lucas 2026-12-04: "a debug
    /// setting where you can toggle them back on, for now it should be off by default"): the row starts with the
    /// field, and the switch brings the buttons back with no new offer.
    @Test func theRowStartsWithTheFieldUntilTheDebugSwitchShowsTheButtons() throws {
        Self.placement(.compact, navigation: false)
        defer { Self.placement(nil) }
        #expect(!OmnibarNavigationButtons.shows)
        let (chrome, window) = Self.chrome(navigation: true)
        defer { window.close() }
        let field = chrome.hosted.rowField
        let take = try #require(field.takeTabRowField(Self.offer(), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        let (bar, group) = (chrome.addressBar, chrome.navigationGroup)
        #expect(group.isHidden, "no Back, Forward or Reload in the row")
        #expect(abs(bar.frame.minX - 5) < 0.5 && abs(bar.frame.width - Self.block) < 0.5, "the field starts where the first tab did, 300 pt wide")
        #expect(abs(take.lead - (5 + Self.block + 6 - 5)) < 0.5, "the strip starts one gap after the field")

        var changes = 0
        field.onTabRowFieldChange = { changes += 1 }
        TunableStore.shared.set(OmnibarNavigationButtons.setting.key, .bool(true))
        field.followNavigationSetting()
        #expect(changes == 1, "the pane hears that the field takes more of the row")
        chrome.layoutSubtreeIfNeeded() // the chrome's layout reports the new take too, until the pane offers again
        #expect(!group.isHidden && group.frame.minX == 5 && abs(bar.frame.minX - 5 - Self.group(window)) < 0.5, "the buttons, then the field")
        let told = changes
        field.followNavigationSetting()
        #expect(changes == told, "no change: nothing to tell")

        // The separate layout: the field starts under the first tab's edge, and the switch puts the buttons before it.
        Self.placement(.separate, navigation: false)
        let (own, ownWindow) = Self.chrome(navigation: true)
        defer { ownWindow.close() }
        #expect(own.navigationGroup.isHidden && abs(own.addressBar.frame.minX - OmnibarStyle.fieldInset(scale: ownWindow.backingScaleFactor)) < 0.5)
        TunableStore.shared.set(OmnibarNavigationButtons.setting.key, .bool(true))
        own.hosted.rowField.followNavigationSetting()
        own.layoutSubtreeIfNeeded()
        #expect(!own.navigationGroup.isHidden && own.addressBar.frame.minX > own.navigationGroup.frame.maxX)
    }

    /// The field reads as a tab in both layouts (Lucas 2026-12-04: "icon alignment with the new tab icon"; "for
    /// separate ... the same height as the new tab and also the same font size"): a tab's height and title size, its
    /// icon the tab icon's side on the tab's inset, on a pixel row, its text one tab gap after the icon.
    @Test(arguments: [OmnibarPlacement.compact, .separate])
    func theFieldTakesTheTabsHeightTextAndIconColumn(layout: OmnibarPlacement) throws {
        Self.placement(layout)
        defer { Self.placement(nil) }
        #expect(OmnibarStyle.barHeight == Metrics.tabHeight && OmnibarStyle.font.pointSize == Typography.tabTitle.pointSize)
        let column = try #require(OmnibarStyle.tabColumn)
        #expect(column.icon == min(Metrics.tabIconSize, OmnibarStyle.chipSize) && OmnibarStyle.iconSide == column.icon, "the tab icon's side")
        #expect(abs(OmnibarStyle.chipLeading + column.plate - Metrics.tabContentLeadingInset) <= 0.25, "the icon starts at the tab's inset, on pixels")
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

    /// A switch between a New Tab page and a browser tab moves nothing in the row (2026-12-04): the page icon and the
    /// address start at one place, the tabs end at one place, and the next row's buttons come at once.
    @Test func aNewTabPageAndABrowserTabShareOneLayoutInTheRow() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (page, pageWindow) = Self.chrome(navigation: true, newTabRow: true)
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
        #expect(page.addressBar.frame == browser.addressBar.frame)
        #expect(page.addressBar.chip.frame.minX == browser.addressBar.chip.frame.minX && page.addressBar.field.frame.minX == browser.addressBar.field.frame.minX)

        #expect(page.navigationGroup.frame == browser.navigationGroup.frame && !page.navigationGroup.isHidden,
                "the page's row shows the buttons too, so the field starts at one place")
        #expect(!page.backButton.isEnabled && !page.forwardButton.isEnabled, "dimmed: the page has no history")
        #expect(page.reloadButton.isEnabled && browser.reloadButton.isEnabled, "Reload as on a new browser tab")

        // Nothing animates between two rows while a field can sit in the tab row: each row shows in its own layout at once.
        #expect(OmnibarRowMorph(from: browser, to: page) == nil && OmnibarRowMorph(from: page, to: browser) == nil)
        #expect(!browser.navigationGroup.isHidden && browser.navigationGroup.alphaValue == 1 && browser.showsNavigation)

        // Out of the row the two rows are one layout too (Lucas 2026-12-04: "identical to how new browser page is").
        Self.placement(.separate)
        _ = page.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        _ = browser.hosted.rowField.takeTabRowField(Self.offer(), from: Self.pane)
        page.layoutSubtreeIfNeeded()
        browser.layoutSubtreeIfNeeded()
        #expect(!page.navigationGroup.isHidden && page.navigationGroup.frame == browser.navigationGroup.frame)
        #expect(page.addressBar.frame == browser.addressBar.frame && page.addressBar.frame.minX > page.navigationGroup.frame.maxX)
    }

    /// A field that moves into the tab row under a pointer that does not move drops its hover (2026-12-04: a click on a
    /// tab left the field lit).
    @Test func aFieldThatMovesIntoTheRowUnderAStillPointerDropsItsHover() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (chrome, window) = Self.chrome(navigation: true, newTabRow: true)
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
        let (page, pageWindow) = Self.chrome(navigation: true, newTabRow: true)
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
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let take = try #require(chrome.hosted.rowField.takeTabRowField(Self.offer(leading: 80), from: Self.pane))
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.navigationGroup.frame.minX == 80 && abs(chrome.addressBar.frame.minX - 80 - Self.group(window)) < 0.5)
        #expect(abs(take.lead + 5 - (80 + Self.group(window) + Self.block + 6)) < 0.5, "the strip's own gap before its first tab is part of the gap")
    }

    /// The app's own rows: a New Tab page's shows Back, Forward and Reload as a new browser tab's (Lucas 2026-12-04:
    /// "it should be identical to how new browser page is"), in the separate layout too. A pane's own field (a
    /// terminal's) dims all three.
    @Test func theNewTabPagesRowShowsBackForwardAndReloadAsABrowserTabs() {
        Self.placement(.separate) // the debug switch on: the buttons show
        defer { Self.placement(nil) }
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let page = NewTabOmnibarRow(key: "t1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        #expect(page.chrome.showsNavigation && !page.chrome.navigationGroup.isHidden)
        #expect(!page.chrome.backButton.isEnabled && !page.chrome.forwardButton.isEnabled && page.chrome.reloadButton.isEnabled)
        let (browser, window) = Self.chrome(navigation: true)
        defer { window.close() }
        #expect(OmnibarRowMorph(from: page.chrome, to: browser) == nil && OmnibarRowMorph(from: browser, to: page.chrome) == nil, "one kind of row: nothing slides")

        let own = NewTabOmnibarRow.paneField(key: "t2", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, open: { _ in }, focusPage: {})
        #expect(!own.chrome.backButton.isEnabled && !own.chrome.forwardButton.isEnabled && !own.chrome.reloadButton.isEnabled)
    }
}
