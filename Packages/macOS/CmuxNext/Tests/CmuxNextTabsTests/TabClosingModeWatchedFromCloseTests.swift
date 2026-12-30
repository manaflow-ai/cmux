import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Leo 2026-11-24: "do we never expand out tab widths? we do right? but this one isn't for soem
/// reason? why half of the space taken up by blank!?" After a mouse close the tabs keep their widths
/// until the pointer leaves the strip (Chrome's closing mode). The watch that ends the mode started
/// only on the strip's exit event, so a missed exit left three narrow tabs and an empty half bar.
/// The mode is watched from the close itself.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabClosingModeWatchedFromCloseTests {
    /// A strip in a window, as the app has it: it reads its tabs when it enters one (`TabStripView.viewDidMoveToWindow`).
    private func strip(count: Int) throws -> (TabStripView, NSWindow) {
        let model = TabStripModel(tabs: (0..<count).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0)") },
                                  selectedID: TabID("tab0"))
        let strip = TabStripView(model: model)
        let frame = NSRect(x: 0, y: 0, width: 700, height: TabStripView.preferredHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        strip.frame = frame
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()
        model.intentHandler = { [unowned model] intent in
            if case .close(let id, _) = intent { model.tabs.removeAll { $0.id == id } }
        }
        try #require(strip.result.slots.count == count, "the strip lays out every tab before one closes")
        return (strip, window)
    }

    @Test func aMouseCloseIsWatchedWithNoExitEvent() throws {
        let (strip, window) = try strip(count: 12)
        defer { window.close() }
        // A tab before the last: closing the last keeps the previous width (`TabLayoutEngine.closingModeWidth`), so the
        // remaining tabs may grow back toward the pointer.
        strip.close(TabID("tab5"), source: .mouse)
        #expect(strip.closingModeWidth != nil, "a mouse close holds the tabs' widths")
        #expect(strip.closingWatch.isWatching, "and something is watching for the pointer to leave, with no exit event sent")
        strip.closingWatch.exit()
        #expect(strip.closingModeWidth == nil, "the watch's exit gives the tabs the whole bar again")
        #expect(!strip.closingWatch.isWatching)
    }

    @Test func aKeyboardCloseHoldsNothing() throws {
        let (strip, window) = try strip(count: 12)
        defer { window.close() }
        // The same tab as above: only how it is closed differs.
        strip.close(TabID("tab5"), source: .contextMenu)
        #expect(strip.closingModeWidth == nil)
        #expect(!strip.closingWatch.isWatching)
    }
}
