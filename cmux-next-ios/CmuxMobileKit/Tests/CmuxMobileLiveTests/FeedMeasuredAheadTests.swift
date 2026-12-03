#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileMarkdown
import Foundation
import SwiftUI
import Testing
import UIKit

/// #69448's review findings: a web body's height measured ahead, off screen (`FeedListController.measureAhead`).
/// - The row shows its stand-in text until a web view draws the body (the Feed still), so a measured height shorter
///   than that text never cuts it: the row keeps room for it whole, and the drawn height goes in at rest.
/// - A measure made for a width or text size the Feed no longer has is dropped, with every height measured ahead,
///   so a row comes in at a height measured for the geometry it shows at.
@MainActor @Suite(.serialized) struct FeedMeasuredAheadTests {
    /// Six inline-math lines joined by single newlines: Markdown makes them one paragraph, while the stand-in
    /// (`WebMarkdownSpeech.standIn`) keeps each line, so the stand-in is taller than the drawing.
    static let lines = (1 ... 6).map { "Step \($0): $d_\($0) = d_0 2^{\($0)}$" }.joined(separator: "\n")

    static func layout(_ item: FeedItem, _ state: FeedRowState) -> FeedRowLayout {
        let category = UIContentSizeCategory.large
        let key = FeedRowKey(item: item, state: state, width: 393, textSize: category.rawValue)
        return FeedRowLayout.make(key, styles: NativeTextStyles(category: category), scale: 3)
    }

    static func webHeight(_ layout: FeedRowLayout) -> CGFloat? {
        if case .web(_, let height, _) = layout.body.content { return height }
        return nil
    }

    @Test func aHeightMeasuredAheadKeepsRoomForTheStandIn() throws {
        let item = FeedListPlanTests.item("m", Self.lines, ago: 1)
        var state = FeedRowState()
        let estimated = try #require(Self.webHeight(Self.layout(item, state)), "the body is not the web renderer's")
        state.webHeight = 27
        state.webAhead = true
        let ahead = try #require(Self.webHeight(Self.layout(item, state)))
        state.webAhead = false
        let drawn = try #require(Self.webHeight(Self.layout(item, state)))
        #expect(drawn == 27, "a drawn height is the row's (\(drawn))")
        // The stand-in's six lines are taller than one 27 pt line: the measured height alone cut them.
        #expect(ahead > 27 + 0.5, "a height measured ahead (27) cut the stand-in text: the body is \(ahead) pt, its estimate \(estimated)")
    }

    @MainActor struct Rig {
        let list: FeedListController
        let window: UIWindow
        let items: [FeedItem]
    }

    static func rig() async -> Rig {
        let items = (0 ..< 80).map { FeedWebEngineBoundTests.mathItem($0, salt: " \(UUID().uuidString.prefix(6))") }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        await FeedVisibleRowsTests.settle(window, list, rows: items.count)
        await FeedReaderStaysTests.Rig.endUpdates(window)
        return Rig(list: list, window: window, items: items)
    }

    /// A measure that comes back after the width changed is dropped; one for the current width is kept, and a width
    /// change drops it too.
    @Test func aHeightMeasuredForAnOldWidthIsDropped() async throws {
        let rig = await Self.rig()
        defer { rig.window.isHidden = true }
        let item = try #require(rig.items.last)
        // Not measured yet (far below the screen, never prefetched in a list at rest at its top).
        try #require(rig.list.webHeightState(item.id).height == nil, "the last row already has a height")
        rig.list.measuredAhead(item.id, markdown: item.markdown, height: 33, geometry: rig.list.webGeometry &- 1)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        #expect(rig.list.webHeightState(item.id).height == nil, "a height measured for an old width went in")
        #expect(rig.list.heldHeightCount == 0, "a height measured for an old width is held")

        rig.list.measuredAhead(item.id, markdown: item.markdown, height: 33, geometry: rig.list.webGeometry)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        let kept = rig.list.webHeightState(item.id)
        #expect(kept.height == 33 && kept.ahead, "a height measured for the current width did not go in as measured ahead (\(kept))")

        let geometry = rig.list.webGeometry
        rig.window.frame.size.width = 874
        rig.window.layoutIfNeeded()
        // The list takes a new width a run-loop turn after the layout pass that saw it.
        for _ in 0 ..< 10 where rig.list.webGeometry == geometry {
            try? await Task.sleep(for: .milliseconds(16))
        }
        #expect(rig.list.webGeometry != geometry, "the width change did not renumber the geometry")
        #expect(rig.list.webHeightState(item.id).height != 33, "a height measured ahead at the old width stayed after the width changed")
    }

    /// A drawn height of a row off screen was for the old width too: a width change drops it, so the row is measured
    /// again before it scrolls in (#73159's review).
    @Test func aDrawnHeightOffScreenIsDroppedAtANewWidth() async throws {
        let rig = await Self.rig()
        defer { rig.window.isHidden = true }
        let item = try #require(rig.items.last)
        rig.list.rowWebHeight(item.id, 41)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        let drawn = rig.list.webHeightState(item.id)
        try #require(drawn.height == 41 && !drawn.ahead, "the drawn height did not go in (\(drawn))")
        let geometry = rig.list.webGeometry
        rig.window.frame.size.width = 874
        rig.window.layoutIfNeeded()
        for _ in 0 ..< 10 where rig.list.webGeometry == geometry {
            try? await Task.sleep(for: .milliseconds(16))
        }
        #expect(rig.list.webHeightState(item.id).height != 41, "a row off screen kept the height drawn at the old width")
    }

    /// The row's own web view drew its body, and a measure made ahead lands while that height is still on its way
    /// (held, or in the batch being built): the drawing wins, and the row does not keep room for a stand-in it no
    /// longer shows (#73159's review).
    @Test func aLateMeasureNeverReplacesTheDrawing() async throws {
        let rig = await Self.rig()
        defer { rig.window.isHidden = true }
        let item = try #require(rig.items.last)
        rig.list.rowWebHeight(item.id, 41)
        rig.list.measuredAhead(item.id, markdown: item.markdown, height: 33, geometry: rig.list.webGeometry)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        let state = rig.list.webHeightState(item.id)
        #expect(state.height == 41 && !state.ahead, "a measure made ahead replaced the row's drawn height (\(state))")
    }

    /// A row's own web view draws the height it was measured at: the row gives back the room it kept for the stand-in.
    @Test func theDrawingTakesBackTheStandInsRoom() async throws {
        let rig = await Self.rig()
        defer { rig.window.isHidden = true }
        let item = try #require(rig.items.last)
        rig.list.measuredAhead(item.id, markdown: item.markdown, height: 33, geometry: rig.list.webGeometry)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        try #require(rig.list.webHeightState(item.id).ahead, "the height did not go in as measured ahead")
        rig.list.rowWebHeight(item.id, 33)
        await FeedReaderStaysTests.Rig.endUpdates(rig.window)
        let drawn = rig.list.webHeightState(item.id)
        #expect(drawn.height == 33 && !drawn.ahead, "the drawn height (the measured one) left the row keeping room for its stand-in (\(drawn))")
    }
}
#endif
