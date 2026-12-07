import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextDesignTestSupport
import Testing

/// The pane's side of the address field in the tab row (``PaneTabRowFieldRow``, `OmnibarPlacement`): the pane offers
/// its tab row to the shown view's field, the strip takes what the field leaves, and a view with no field gets the
/// pane's own field row.
@MainActor @Suite(.designSettingsHeld, .serialized) struct PaneTabRowFieldRowTests {
    final class Field: NSView, PaneTabRowFieldHosting {
        var answer: PaneTabRowFieldTake?
        var offers: [PaneTabRowFieldOffer?] = []
        var onTabRowFieldChange: (() -> Void)?
        /// What the pane said of its tabs' dimming, at each layout.
        var dims: [Bool] = []
        func takeTabRowField(_ offer: PaneTabRowFieldOffer?, from pane: AnyObject) -> PaneTabRowFieldTake? {
            offers.append(offer)
            return offer == nil ? nil : answer
        }
        func tabsDim(_ dims: Bool) { self.dims.append(dims) }
    }

    final class PaneView: NSView, PaneTabRowFieldPane { let rowField = PaneTabRowFieldRow() }

    @MainActor struct Pane {
        let view = PaneView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let strip = NSView()
        let content = NSView()
        var row: PaneTabRowFieldRow { view.rowField }
        let frame = NSRect(x: 0, y: 0, width: 940, height: 41)

        init() { view.addSubview(strip) }

        func place(field: Field?, shows: Bool = true, keeps: Bool = false, kept: Field? = nil) {
            row.place(strip, in: frame, pane: view, content: shows ? content : nil, field: field, keeps: keeps, keptField: kept, tabs: (5.5, 5), tools: 60)
        }
    }

    static func placement(_ value: OmnibarPlacement?) { DesignSettings.shared.browserAddressBarLayout = value ?? .separate }

    @Test func theStripStartsAfterTheFieldAndEndsBeforeItsButtons() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, field) = (Pane(), Field())
        field.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        pane.place(field: field)
        #expect(pane.strip.frame == NSRect(x: 306, y: 0, width: 940 - 100 - 306, height: 41))
        #expect(pane.row.liesUnderRow, "the view lies under the row: its field draws there")
        #expect(PaneTabRowFieldRow.followsField(pane.strip), "the strip's pane says that it starts after a field")
        let offer = try #require(field.offers.last ?? nil)
        #expect(offer.height == 41 && offer.tabTop == 5.5 && offer.tabInset == 5)
        #expect(offer.leading == 5, "no traffic lights over the row: the field starts where the first tab did")
        #expect(offer.width == 940 && offer.trailingInset == 60, "the row less the pane's own buttons")
        #expect(offer.gap == offer.tabInset, "as far from the first tab as from the pane's edge")
        #expect(pane.row.ownRow == nil, "a view with a field never gets the pane's own row")
        // A view that leaves the strip no slot for the pane's buttons, and one whose strip keeps a slot for another
        // tab's buttons (100, where the field's buttons lie too): the tabs end at the same place.
        for width in [1000, 900] as [CGFloat] {
            pane.row.place(pane.strip, in: NSRect(x: 0, y: 0, width: width, height: 41), pane: pane.view, content: pane.content, field: field, tabs: (5.5, 5), tools: 60)
            #expect(pane.strip.frame == NSRect(x: 306, y: 0, width: 940 - 100 - 306, height: 41))
        }
        // A slot wider than the field's buttons and the pane's own: the slot wins.
        pane.row.place(pane.strip, in: NSRect(x: 0, y: 0, width: 800, height: 41), pane: pane.view, content: pane.content, field: field, tabs: (5.5, 5), tools: 60)
        #expect(pane.strip.frame.maxX == 800)
    }

    final class LineHost: NSView, PaneLeadingLineHosting {
        var cover: CGFloat = 0
        func leadingLineCover(of row: CGRect) -> CGFloat { cover }
    }
    final class TwoXWindow: NSWindow { override var backingScaleFactor: CGFloat { 2 } }

    /// Lucas 2026-12-05: "the spacing to the right of the omnibar needs a 0.5px haircut, its still not the exact same
    /// as the spacing from the left of the omnibar. we need this to be pixel perfect". Measured at 2x beside the
    /// sidebar's border, which is centered on the pane's edge: 9 px from the line to the field, 10 px from the field
    /// to the first tab.
    @Test func theGapAfterTheFieldIsWhatShowsBeforeIt() throws {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, field, host) = (Pane(), Field(), LineHost(frame: NSRect(x: 0, y: 0, width: 1200, height: 600)))
        field.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        let window = TwoXWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.addSubview(pane.view)
        pane.place(field: field)
        #expect(try #require(field.offers.last ?? nil).gap == 5, "no line over the pane's edge: the strip's own gap")
        host.cover = 0.5
        pane.place(field: field)
        #expect(try #require(field.offers.last ?? nil).gap == 4.5, "half a point of the pane lies under the line")
        host.cover = 0.7
        pane.place(field: field)
        #expect(try #require(field.offers.last ?? nil).gap == 4.5, "on the display's pixels")
    }

    @Test func aFieldThatDeclinesLeavesTheRowToTheTabs() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, field) = (Pane(), Field())
        var made = 0
        pane.row.makeOwnRow = { made += 1; return Field() }
        pane.place(field: field) // answer nil: too narrow for the field, or its toolbar is hidden
        #expect(pane.strip.frame == pane.frame)
        #expect(!pane.row.liesUnderRow && !PaneTabRowFieldRow.followsField(pane.strip))
        #expect(made == 0, "the view has a field: the pane adds none of its own")
    }

    @Test func theShippedPlacementOffersNoRow() {
        Self.placement(.separate)
        defer { Self.placement(nil) }
        let (pane, field) = (Pane(), Field())
        field.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        pane.place(field: field)
        #expect(field.offers.count == 1 && field.offers[0] == nil)
        #expect(pane.strip.frame == pane.frame)
        #expect(!pane.row.liesUnderRow)
        #expect(field.dims == [false], "the field under the row still hears whether the tabs dim (no window: they do not)")
    }

    @Test func aViewWithNoFieldGetsThePanesOwnRowInTheCompactLayout() throws {
        Self.placement(.separate)
        defer { Self.placement(nil) }
        let (pane, own) = (Pane(), Field())
        own.answer = PaneTabRowFieldTake(lead: 306, trail: 0)
        var made = 0
        pane.row.makeOwnRow = { made += 1; return own }
        pane.place(field: nil)
        #expect(made == 0 && pane.strip.frame == pane.frame, "the separate layout: a terminal's row is the tabs'")

        Self.placement(.compact)
        pane.place(field: nil)
        pane.place(field: nil)
        #expect(made == 1, "made once, on its first use")
        #expect(own.superview === pane.view && !own.isHidden)
        #expect(own.frame == NSRect(x: 0, y: 0, width: 311, height: 41), "as wide as its field and the gap after it")
        #expect(pane.strip.frame.minX == 306)
        #expect(!pane.row.liesUnderRow, "the pane's row, not the view's: the view stays below the tab row")
        #expect(pane.row.shownOwnRow === own)

        pane.place(field: nil, shows: false)
        #expect(own.isHidden && pane.row.shownOwnRow == nil && pane.strip.frame == pane.frame)
    }

    /// A terminal's row shows no page buttons. It keeps their room once a tab of the pane showed them: in a full row
    /// the tabs then keep their width on a switch between a browser tab and a terminal.
    @Test func thePanesOwnRowKeepsTheRoomOfThePageButtons() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, field, own) = (Pane(), Field(), Field())
        own.answer = PaneTabRowFieldTake(lead: 306, trail: 0)
        pane.row.makeOwnRow = { own }
        pane.place(field: nil)
        #expect(pane.strip.frame.maxX == 940, "a pane that showed no page buttons: the tabs take the row")
        field.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        pane.place(field: field)
        let end = pane.strip.frame.maxX
        #expect(end == 840)
        pane.place(field: nil)
        #expect(pane.row.shownOwnRow === own && pane.strip.frame.maxX == end && pane.strip.frame.minX == 306)
        field.answer = nil // the field declines (its toolbar is hidden): no field in the row, the tabs take it all
        pane.place(field: field)
        #expect(pane.strip.frame == pane.frame)
    }

    /// A view's own field with no page buttons (the Markdown tab's) keeps the room too, as the pane's own row does.
    @Test func aFieldWithNoButtonsKeepsTheRoomOfThePageButtons() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, browser, markdown) = (Pane(), Field(), Field())
        browser.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        markdown.answer = PaneTabRowFieldTake(lead: 306, trail: 0)
        pane.place(field: browser)
        let end = pane.strip.frame.maxX
        pane.place(field: markdown)
        #expect(end == 840 && pane.strip.frame.maxX == end, "a tab switch moves no tab's end")
        pane.place(field: browser)
        #expect(pane.strip.frame.maxX == end)
    }

    @Test func theNextViewsFieldTakesTheRowAndTheLastGivesItUp() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, first, second) = (Pane(), Field(), Field())
        first.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        second.answer = PaneTabRowFieldTake(lead: 206, trail: 0)
        pane.place(field: first)
        pane.place(field: second)
        #expect(first.offers.last == .some(nil), "the field that left the pane hears that its row is gone")
        #expect(pane.strip.frame.minX == 206)
        pane.row.withdraw()
        #expect(second.offers.last == .some(nil))
        #expect(!pane.row.liesUnderRow && !PaneTabRowFieldRow.followsField(pane.strip), "a strip in a row with no field starts as the shipped one")
    }

    /// While a paint hold keeps a view on screen, its field keeps the row and the strip follows it. The next view's
    /// field takes the offer too, unseen, so its view has its final frame when it draws. The swap withdraws the kept one.
    @Test func aKeptViewsFieldKeepsTheRowUntilTheSwap() {
        Self.placement(.compact)
        defer { Self.placement(nil) }
        let (pane, kept, next, own) = (Pane(), Field(), Field(), Field())
        kept.answer = PaneTabRowFieldTake(lead: 306, trail: 100)
        next.answer = PaneTabRowFieldTake(lead: 206, trail: 0)
        own.answer = PaneTabRowFieldTake(lead: 306, trail: 0)
        pane.row.makeOwnRow = { own }
        pane.place(field: kept)
        pane.place(field: next, keeps: true, kept: kept)
        #expect(kept.offers.last != .some(nil), "the kept field lost the row before the swap")
        #expect(next.offers.last != .some(nil) && pane.row.liesUnderRow, "the next view lies under the row from the start")
        #expect(pane.strip.frame.minX == 306, "the strip follows the field on screen")
        pane.place(field: next)
        #expect(kept.offers.last == .some(nil) && pane.strip.frame.minX == 206, "the swap passes the row on")

        // To a view with no field: the kept field stays, and the pane's own row waits for the swap.
        pane.place(field: nil, keeps: true, kept: next)
        #expect(next.offers.last != .some(nil) && pane.row.shownOwnRow == nil && pane.strip.frame.minX == 206 && !pane.row.liesUnderRow)
        pane.place(field: nil)
        #expect(next.offers.last == .some(nil) && pane.row.shownOwnRow === own)

        // From a view with no field: the pane's own row stays for it while the next field takes the offer.
        pane.place(field: kept, keeps: true, kept: nil)
        #expect(pane.row.shownOwnRow === own && kept.offers.last != .some(nil) && pane.row.liesUnderRow)
        pane.place(field: kept)
        #expect(pane.row.shownOwnRow == nil && pane.strip.frame.minX == 306)
    }

    /// The strip's room past + depends on the field (`TabStripView.titlebarTrailingRoom`): the strip lays out again
    /// when a field takes or leaves the row.
    @Test func theStripLaysOutAgainWhenAFieldTakesOrLeavesTheRow() {
        let (pane, strip) = (PaneView(), AskedPane())
        pane.addSubview(strip)
        let before = strip.asks
        pane.rowField.note(strip, followsField: true)
        #expect(strip.asks == before + 1 && PaneTabRowFieldRow.followsField(strip))
        pane.rowField.note(strip, followsField: true)
        #expect(strip.asks == before + 1, "no change: no layout")
        pane.rowField.withdraw()
        #expect(strip.asks == before + 2 && !PaneTabRowFieldRow.followsField(strip))
    }

    /// Counts the layouts its strip asked of it.
    final class AskedPane: NSView {
        var asks = 0
        override var needsLayout: Bool {
            get { super.needsLayout }
            set { if newValue { asks += 1 }; super.needsLayout = newValue }
        }
    }

    /// A field under the tab row copies the tabs too (the selected tab's fill in a window that is not main): the
    /// strip's change lays its pane out again in both layouts.
    @Test(arguments: [OmnibarPlacement.separate, .compact])
    func aStripChangeLaysThePaneOutAgainInBothLayouts(layout: OmnibarPlacement) {
        let (pane, strip) = (AskedPane(), NSView())
        pane.addSubview(strip)
        Self.placement(layout)
        defer { Self.placement(nil) }
        let before = pane.asks
        PaneTabRowFieldRow.relay(from: strip)
        #expect(pane.asks == before + 1, "\(layout): the pane lays its row out again")
        PaneTabRowFieldRow.relay(from: nil)
        #expect(pane.asks == before + 1, "no strip: nothing to lay out")
    }
}
