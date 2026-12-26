import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// A tab whose browser profile differs from its workspace's draws the profile's dot only when the
/// profile has a color; a colorless profile draws no mark at all (Leo 2026-12-15: "why is there this
/// empty dot circle on the right in the chief web page tabs? should we remove them?"), and the title
/// keeps the room. Read from the strip as drawn.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabProfileBadgeDotTests {
    static func cell(_ badge: TabProfileBadge?) throws -> (cell: TabCell, window: NSWindow) {
        var item = TabItem(id: TabID("tab"), title: "A page with a long enough title")
        item.profileBadge = badge
        let strip = TabStripView(model: TabStripModel(tabs: [item], selectedID: item.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: TabStripView.preferredHeight), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = strip
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        return (try #require(strip.cells[item.id]), window)
    }

    @Test func colorlessProfileDrawsNoBadge() throws {
        let (cell, window) = try Self.cell(TabProfileBadge(name: "Work", color: nil))
        defer { window.closeAfterTest() }
        #expect(cell.profileLayer == nil)
        #expect(cell.item.profileBadge?.name == "Work")
    }

    @Test func coloredProfileDrawsFilledDot() throws {
        let (cell, window) = try Self.cell(TabProfileBadge(name: "Work", color: .blue))
        defer { window.closeAfterTest() }
        let dot = try #require(cell.profileLayer)
        #expect(dot.backgroundColor != nil)
        #expect(dot.borderWidth == 0)
        #expect(dot.opacity == 1)
        #expect(dot.frame.width == TabCell.profileDotSize)
    }

    @Test func losingTheColorRemovesTheDot() throws {
        let (cell, window) = try Self.cell(TabProfileBadge(name: "Work", color: .blue))
        defer { window.closeAfterTest() }
        #expect(cell.profileLayer != nil)
        var item = cell.item
        item.profileBadge = TabProfileBadge(name: "Work", color: nil)
        cell.update(item: item)
        #expect(cell.profileLayer == nil)
    }
}
