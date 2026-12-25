import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Lucas 2026-12-05: "in compact for the markdown editor there are 2 omnibars". The Markdown tab's own omnibar row
/// (``OmnibarToolbarView``) takes its pane's tab row in the compact layout, at a browser tab's places
/// (``TabRowFieldPlaces``), so the pane does not put its own field there over it.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarToolbarTabRowTests {
    static let offer = PaneTabRowFieldOffer(height: 41, tabTop: 5.5, tabHeight: 30, leading: 5, tabInset: 5, width: 1400,
                                            trailingInset: 60, gap: 5, dims: false)
    static func placement(_ value: OmnibarPlacement?) { DesignSettings.shared.browserAddressBarLayout = value ?? .separate }
    static func row(navigation: Bool = true) -> OmnibarToolbarView {
        let row = OmnibarToolbarView(suggestionEngine: OmniboxSuggestionEngine(), navigation: navigation)
        row.frame = NSRect(x: 0, y: 0, width: 1400, height: 41)
        return row
    }

    @Test func aRowWithButtonsTakesTheTabRowAtABrowserTabsPlaces() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (row, pane) = (Self.row(), NSObject())
        // In a 2x window, as in the app: the row is on the window's pixel grid (half points).
        let window = TwoXWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(row)
        let places = TabRowFieldPlaces(offer: Self.offer, scale: 2)
        let take = try #require(row.takeTabRowField(Self.offer, from: pane))
        #expect(take == places.take(trail: 0), "the rule of a browser tab's field")
        #expect(take.lead == places.edge, "the tabs start one strip end gap after the field")
        #expect(row.preferredHeight == 41, "the row is the tab row's height")
        row.layoutSubtreeIfNeeded()
        #expect(row.addressBar.frame.maxX == places.edge)
        #expect(row.addressBar.frame.minY == places.barTop, "centered on the tabs")
        #expect(row.backButton?.superview?.frame.minX == 5, "Back starts where the first tab did")
        #expect(BrowserTabRowField.isInTabRow(row.addressBar) && BrowserTabRowField.isInTabRow(row.addressBar.field), "the bar and the views in it")

        // The pane withdraws its row: the field goes back to the row's end.
        #expect(row.takeTabRowField(nil, from: pane) == nil)
        row.layoutSubtreeIfNeeded()
        // On the 2x window pixel grid: the inset is fractional (2.3 pt at Default), so the field ends on
        // the nearest half point.
        #expect(row.addressBar.frame.maxX == ((1400 - OmnibarStyle.toolbarInset) * 2).rounded() / 2)
        #expect(!BrowserTabRowField.isInTabRow(row.addressBar))
        #expect(row.preferredHeight == OmnibarStyle.toolbarHeight(scale: OmnibarStyle.scale(of: row)))
    }

    @Test func aRowDeclinesUnderThePageWithNoButtonsInANarrowRowAndInTheSeparateLayout() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let pane = NSObject()
        let under = Self.row()
        under.sitsAtTop = false
        #expect(under.takeTabRowField(Self.offer, from: pane) == nil, "a row under its page")
        #expect(Self.row(navigation: false).takeTabRowField(Self.offer, from: pane) == nil, "a row with no Back, Forward and Reload")
        var narrow = Self.offer
        narrow.width = 600
        #expect(Self.row().takeTabRowField(narrow, from: pane) == nil, "no room for the field and two whole tabs")
        Self.placement(.separate)
        #expect(Self.row().takeTabRowField(Self.offer, from: pane) == nil, "the field's own row")
    }

    @Test func aRowThatLeavesTheTopTellsItsPane() {
        let row = Self.row()
        var changes = 0
        row.onTabRowFieldChange = { changes += 1 }
        row.sitsAtTop = false
        row.sitsAtTop = false
        row.sitsAtTop = true
        #expect(changes == 2)
    }

    @Test func aPaneThatTheRowLeftWithdrawsNothing() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (row, old, new) = (Self.row(), NSObject(), NSObject())
        _ = row.takeTabRowField(Self.offer, from: old)
        _ = row.takeTabRowField(Self.offer, from: new)
        #expect(row.takeTabRowField(nil, from: old) == nil)
        #expect(BrowserTabRowField.isInTabRow(row.addressBar), "the new pane's offer stays")
    }

    @Test func theFieldDimsWithTheTabs() {
        let row = Self.row()
        row.tabsDim(true)
        #expect(row.addressBar.pill.tabFillShare == PaneTabRowFieldRow.backgroundWindowFillShare)
        row.tabsDim(false)
        #expect(row.addressBar.pill.tabFillShare == 1)
    }

    @Test func theCardIsClippedToThePageOrInTheTabRowToWhatHoldsThePageAndTheRow() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (host, bar, page, row) = (NSView(), NSView(), NSView(), Self.row())
        bar.addSubview(row)
        [bar, page].forEach(host.addSubview)
        row.cardClip = page
        #expect(row.shownCardClip === page)
        _ = row.takeTabRowField(Self.offer, from: NSObject())
        #expect(row.shownCardClip === host, "the field stands over the tab row, which the page does not reach")
    }
}
