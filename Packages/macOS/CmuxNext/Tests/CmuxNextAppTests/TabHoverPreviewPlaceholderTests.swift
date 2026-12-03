import AppKit
@testable import CmuxNextDesign
import CmuxNextResources
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing
import CmuxNextWakeupsTestSupport

/// Leo 2026-11-22, of a GitHub tab's hover card with an empty frame and a globe: "hm. if the previews dont show
/// up, what's the point?". The detector: a hover card never shows the placeholder glyph for a tab that has loaded
/// before (its picture is known), and a tab with no picture gets the compact card (title, place, memory), never an
/// empty frame.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabHoverPreviewPlaceholderTests {
    /// `known`: tabs with a picture kept from before (`hasPreview`); `gives`: tabs whose fetch returns a picture.
    private final class Previews: TabPreviewProvider {
        let known: Set<String>
        let gives: Set<String>
        let image: CGImage? = AATabHoverCardSweepGalleryTests.page(seed: 7)

        init(known: Set<String>, gives: Set<String>) { (self.known, self.gives) = (known, gives) }

        func previewImage(for tab: TabID, maxPixelSize: CGSize) async -> CGImage? { gives.contains(tab.rawValue) ? image : nil }
        func hasPreview(for tab: TabID) -> Bool { known.contains(tab.rawValue) }
    }

    private struct Strip {
        let strip: TabStripView
        let window: NSWindow
        let coordinator: HoverCardCoordinator
        let clock: ManualClock
        let previews: Previews
        let source: MockResourceSource

        var card: TabHoverCardController { strip.hoverCard }

        func cardHeight() throws -> CGFloat {
            let screen = NSRectFromString(try #require(coordinator.report["card_frame"]))
            try #require(screen.height > 0, "no card on screen")
            return screen.height
        }

        /// Rests on tab `id` until its card shows, then lets its picture fetch land.
        func hover(_ id: String) async throws {
            let cell = try #require(strip.cells[TabID(id)])
            strip.updateHover(at: strip.convert(CGPoint(x: cell.frame.midX, y: cell.frame.midY), from: strip.tabsClip), moved: true)
            if coordinator.machine.shownTarget == nil {
                try await clock.waitForSleeper()
                clock.advance(by: DesignSettings.shared.hoverCardDelay + .milliseconds(100))
            }
            let target = TabHoverCardController.targetID(TabID(id))
            for _ in 0..<500 where !coordinator.isShowing(target) { try await Task.sleep(for: .milliseconds(10)) }
            try #require(coordinator.isShowing(target), "resting on tab \(id) showed no card")
            for _ in 0..<40 { await Task.yield() }
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(10)) }
            for _ in 0..<40 { await Task.yield() }
        }

        func tearDown() {
            coordinator.dismiss(.action)
            coordinator.panel?.closeAfterTest()
            window.contentView = nil
            window.close()
        }
    }

    private static func strip(_ previews: Previews) -> Strip {
        _ = NSApplication.shared
        let tabs = ["a", "b", "c", "d"].map { id in
            var item = TabItem(id: TabID(id), title: "github.com", subtitle: "https://github.com/manaflow-ai/cmux/pull/\(id)")
            item.hover = TabHoverFacts(kind: .browser)
            return item
        }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("a")))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 400, width: 900, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let clock = ManualClock()
        let coordinator = HoverCardCoordinator(clock: clock)
        coordinator.appIsActive = { true }
        coordinator.hoverCardsEnabled = { true }
        coordinator.mouseButtonDown = { false }
        coordinator.windowNumberAt = { [weak window] _ in window?.windowNumber }
        coordinator.pointerLocation = { .zero }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
        window.contentView = content
        strip.frame = NSRect(x: 0, y: 400 - TabStripView.preferredHeight, width: 900, height: TabStripView.preferredHeight)
        content.addSubview(strip)
        strip.hoverCards = coordinator
        strip.hoverCard.previewProvider = previews
        let source = MockResourceSource(tabs: tabs.map { TabResourceSources(tabID: $0.id.rawValue, title: $0.title, kind: .webkit, processes: []) })
        strip.hoverCard.resources.setSource(source)
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        return Strip(strip: strip, window: window, coordinator: coordinator, clock: clock, previews: previews, source: source)
    }

    /// The detector: a tab that has loaded before shows its picture, never the placeholder.
    @Test func aTabThatLoadedBeforeNeverShowsThePlaceholder() async throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let s = Self.strip(Previews(known: ["a", "b", "c"], gives: ["a", "b", "c"]))
        defer { s.tearDown() }
        for id in ["b", "c", "b"] {
            try await s.hover(id)
            #expect(s.card.showsPictureFrame, "tab \(id) loaded before, and its card has no picture")
            #expect(!s.card.showsPlaceholder, "tab \(id) loaded before, and its card shows the placeholder")
            #expect(s.card.shownThumbnail != nil, "tab \(id)'s picture never landed")
        }
    }

    /// A tab with no picture gets the compact card: no frame, shorter than a card with a picture.
    @Test func aTabWithNoPictureGetsTheCompactCard() async throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let s = Self.strip(Previews(known: ["b"], gives: ["b"]))
        defer { s.tearDown() }
        try await s.hover("b")
        let framed = try s.cardHeight()
        try await s.hover("c")
        #expect(!s.card.showsPictureFrame, "a tab with no picture has an empty frame")
        #expect(!s.card.showsPlaceholder)
        #expect(try s.cardHeight() < framed - 40, "the compact card is not shorter than a card with a picture")
    }

    /// A kept picture that cannot be read folds the frame: the card never stays on the placeholder.
    @Test func aPictureThatFailsFoldsTheFrame() async throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let s = Self.strip(Previews(known: ["c"], gives: []))
        defer { s.tearDown() }
        try await s.hover("c")
        #expect(!s.card.showsPictureFrame, "the card kept an empty frame after the picture failed")
        #expect(!s.card.showsPlaceholder, "the card kept the placeholder after the picture failed")
    }

    /// A tab pictured for the first time (none kept, its content gave one) gets the frame with its picture.
    @Test func aFirstPictureBringsTheFrame() async throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let s = Self.strip(Previews(known: [], gives: ["d"]))
        defer { s.tearDown() }
        try await s.hover("d")
        #expect(s.card.showsPictureFrame, "the tab's first picture did not show")
        #expect(!s.card.showsPlaceholder)
        #expect(s.card.shownThumbnail != nil)
    }
}
