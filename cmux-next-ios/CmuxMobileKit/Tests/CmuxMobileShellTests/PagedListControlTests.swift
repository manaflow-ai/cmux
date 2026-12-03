#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Scrolling a list from its screen (``PagedListControl``, verify/paged-list.md "Scrolling from the
/// screen"): a row to the top, the middle or just into view, with and without animation; the
/// completion runs once with how it ended; a row the list doesn't hold is reported and nothing
/// moves; rows landing on the way retarget the scroll; and the scroll is the person's own move,
/// which the frame-shift measure does not count (SH-11).
@MainActor
@Suite(.serialized) struct PagedListControlTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let control = PagedListControl<Int>()
        let probe = PagedListProbe()
        var worstShift: CGFloat = 0
        var list: PagedListCollectionView { controller.collectionView }

        init(rows: Range<Int> = 0 ..< 200) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            controller.attach(control)
            probe.frameShift = { [weak self] shift in
                guard let self, abs(shift) > abs(self.worstShift) else { return }
                self.worstShift = shift
            }
            controller.probe = probe
            controller.update(items: rows.map { Row(id: $0) }, edge: .end)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// Runs frames until `done` or 3 s.
        func run(until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(3)
            while !done(), Date() < deadline {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
            }
            settle()
        }

        var topEdge: CGFloat { list.adjustedContentInset.top }

        isolated deinit {
            // A finished case leaves no visible window behind for the next one.
            window.isHidden = true
        }
    }

    @Test func aRowScrollsToTheTopWithoutAnimation() throws {
        let host = Host()
        var results: [PagedListScrollResult] = []
        host.control.scrollTo(120, at: .top, animated: false) { results.append($0) }
        #expect(results == [.arrived], "a jump ends before scrollTo returns")
        host.settle()
        let frame = try #require(host.control.frame(of: 120))
        #expect(abs(frame.minY - host.topEdge) <= 0.5, "row 120's top is at \(frame.minY), the top edge at \(host.topEdge)")
        #expect(results == [.arrived], "the completion ran once")
        #expect(abs(host.worstShift) <= 0.5, "the measure counted the scroll as a shift of \(host.worstShift) pt")
    }

    @Test func aRowScrollsToTheTopAnimated() throws {
        let host = Host()
        var results: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { results.append($0) }
        #expect(results.isEmpty, "an animated scroll ends later")
        #expect(host.controller.isSeeking)
        host.run { !results.isEmpty }
        #expect(results == [.arrived])
        let frame = try #require(host.control.frame(of: 150))
        #expect(abs(frame.minY - host.topEdge) <= 0.5, "row 150's top is at \(frame.minY)")
        #expect(abs(host.worstShift) <= 0.5, "the measure counted the scroll as a shift of \(host.worstShift) pt")
        // The place it ended at is kept: a layout pass later, the row is still there.
        host.settle()
        #expect(abs((host.control.frame(of: 150)?.minY ?? -1) - host.topEdge) <= 0.5)
    }

    @Test func aRowScrollsToTheMiddle() throws {
        let host = Host()
        host.control.scrollTo(90, at: .center, animated: false)
        host.settle()
        let frame = try #require(host.control.frame(of: 90))
        let middle = (host.topEdge + host.control.visibleBottom) / 2
        #expect(abs(frame.midY - middle) <= 0.5, "row 90's middle is at \(frame.midY), the visible middle at \(middle)")
    }

    @Test func visibleMovesOnlyAsFarAsItMust() throws {
        let host = Host()
        // Row 2 shows already: nothing moves.
        let offset = host.list.contentOffset.y
        var results: [PagedListScrollResult] = []
        host.control.scrollTo(2, at: .visible) { results.append($0) }
        #expect(results == [.arrived])
        #expect(host.list.contentOffset.y == offset)
        // Row 40 is below: its bottom comes to the visible bottom.
        host.control.scrollTo(40, at: .visible, animated: false)
        host.settle()
        let below = try #require(host.control.frame(of: 40))
        #expect(abs(below.maxY - host.control.visibleBottom) <= 0.5, "row 40's bottom is at \(below.maxY), the visible bottom at \(host.control.visibleBottom)")
        // Row 100 to the top, then row 95 (above) just into view: its top at the top edge.
        host.control.scrollTo(100, at: .top, animated: false)
        host.settle()
        host.control.scrollTo(95, at: .visible, animated: false)
        host.settle()
        let above = try #require(host.control.frame(of: 95))
        #expect(abs(above.minY - host.topEdge) <= 0.5, "row 95's top is at \(above.minY)")
    }

    @Test func aRowTheListDoesNotHoldIsReportedAndNothingMoves() {
        let host = Host()
        let offset = host.list.contentOffset.y
        var results: [PagedListScrollResult] = []
        let asked = Date()
        host.control.scrollTo(9_999, at: .top, animated: true) { results.append($0) }
        // It waits for the row, bounded, then reports it isn't held.
        #expect(results.isEmpty)
        #expect(host.controller.isWaitingToSeek)
        host.run { !results.isEmpty }
        #expect(results == [.notHeld])
        #expect(Date().timeIntervalSince(asked) >= host.controller.seekWaitLimit - 0.05)
        #expect(!host.controller.isSeeking)
        #expect(!host.controller.isWaitingToSeek)
        #expect(host.list.contentOffset.y == offset)
        #expect(host.control.frame(of: 9_999) == nil)
        // A control on no list reports the same.
        var unattached: [PagedListScrollResult] = []
        PagedListControl<Int>().scrollTo(1) { unattached.append($0) }
        #expect(unattached == [.notHeld])
        #expect(PagedListControl<Int>().visibleBottom == .infinity)
    }

    /// A scroll's completion that asks for another scroll: each completion still runs once, and
    /// the one asked last is the one that runs.
    @Test func aScrollAskedFromACompletionRunsAndEndsOnce() {
        let host = Host()
        var a: [PagedListScrollResult] = [], b: [PagedListScrollResult] = [], c: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { result in
            a.append(result)
            host.control.scrollTo(120, at: .top, animated: true) { c.append($0) }
        }
        #expect(host.controller.isSeeking)
        host.control.scrollTo(100, at: .top, animated: true) { b.append($0) }
        #expect(a == [.interrupted])
        #expect(b == [.interrupted])
        host.run { !c.isEmpty }
        #expect(c == [.arrived])
        #expect(!host.controller.isSeeking)
    }

    /// A completion that asks for a scroll that ends at once (a jump) still supersedes the scroll it
    /// ended: the list stays on the jump's row, the asked-for scroll is interrupted.
    @Test func aJumpAskedFromACompletionWinsOverTheScrollItEnded() throws {
        let host = Host()
        var a: [PagedListScrollResult] = [], b: [PagedListScrollResult] = [], c: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { result in
            a.append(result)
            host.control.scrollTo(40, at: .top, animated: false) { c.append($0) }
        }
        host.control.scrollTo(100, at: .top, animated: true) { b.append($0) }
        #expect(a == [.interrupted])
        #expect(c == [.arrived])
        #expect(b == [.interrupted])
        #expect(!host.controller.isSeeking)
        host.settle()
        let frame = try #require(host.control.frame(of: 40))
        #expect(abs(frame.minY - host.topEdge) <= 0.5, "row 40's top is at \(frame.minY)")
    }

    /// A completion that asks again from a path that interrupted it (a finger, the newest-rows jump)
    /// is refused: the finger or the jump owns the offset (review r3 of #73117, M1).
    @Test func aScrollAskedFromAnInterruptingFingerIsRefused() {
        let host = Host()
        var first: [PagedListScrollResult] = [], retry: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { result in
            first.append(result)
            host.control.scrollTo(150, at: .top, animated: false) { retry.append($0) }
        }
        host.list.tracksInTests = true
        let before = host.list.contentOffset.y
        host.controller.scrollViewWillBeginDragging(host.list)
        #expect(first == [.interrupted])
        #expect(retry == [.interrupted], "a retry under the finger was not refused")
        #expect(!host.controller.isSeeking)
        #expect(abs(host.list.contentOffset.y - before) <= 0.5, "the offset moved under the finger")
        // Under a resting finger a jump is refused too.
        var jump: [PagedListScrollResult] = []
        host.control.scrollTo(30, at: .top, animated: false) { jump.append($0) }
        #expect(jump == [.interrupted])
        host.list.tracksInTests = false
    }

    /// A list released mid-scroll still runs the completion, once.
    @Test func aListReleasedMidScrollEndsItsScroll() {
        var results: [PagedListScrollResult] = []
        do {
            let host = Host()
            host.control.scrollTo(150, at: .top, animated: true) { results.append($0) }
            #expect(results.isEmpty)
        }
        // The controller may outlive the host for a run-loop turn (the display link's last frame).
        let deadline = Date().addingTimeInterval(1)
        while results.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        #expect(results == [.notHeld], "the completion ran once, the row no longer held")
    }

    /// A control the screen replaced no longer moves or reads the list; the new one does.
    @Test func aReplacedControlIsDetached() {
        let host = Host()
        let next = PagedListControl<Int>()
        host.controller.attach(next)
        var old: [PagedListScrollResult] = []
        host.control.scrollTo(50, at: .top, animated: false) { old.append($0) }
        #expect(old == [.notHeld])
        #expect(host.control.visibleBottom == .infinity)
        var new: [PagedListScrollResult] = []
        next.scrollTo(50, at: .top, animated: false) { new.append($0) }
        #expect(new == [.arrived])
    }

    /// A second scroll asked while the first runs ends the first (once, interrupted); a drag does too.
    @Test func eachCompletionRunsOnce() {
        let host = Host()
        var first: [PagedListScrollResult] = []
        var second: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { first.append($0) }
        host.control.scrollTo(30, at: .top, animated: false) { second.append($0) }
        host.settle()
        #expect(first == [.interrupted])
        #expect(second == [.arrived])
        var third: [PagedListScrollResult] = []
        host.control.scrollTo(120, at: .top, animated: true) { third.append($0) }
        host.controller.scrollViewWillBeginDragging(host.list)
        host.settle()
        #expect(third == [.interrupted], "the person's drag wins")
        #expect(!host.controller.isSeeking)
    }

    /// Rows land above the row while the scroll runs: the scroll retargets and still puts it at the
    /// top; its completion runs once.
    @Test func aScrollDuringAnArrivalStillLandsOnItsRow() throws {
        let host = Host()
        var results: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { results.append($0) }
        for _ in 0 ..< 4 {
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.016))
        }
        host.controller.update(items: (-10 ..< 200).map { Row(id: $0) }, edge: .end)
        host.run { !results.isEmpty }
        #expect(results == [.arrived])
        let frame = try #require(host.control.frame(of: 150))
        #expect(abs(frame.minY - host.topEdge) <= 0.5, "row 150's top is at \(frame.minY) after rows landed on the way")
        // The rows that landed above moved nothing the reader sees: the list kept its rows in place
        // (review r5 of #73117: no anchor while a scroll ran made them jump by the rows' height).
        #expect(abs(host.worstShift) <= 0.5, "rows landing on the way moved what the reader sees \(host.worstShift) pt")
    }

    /// The row leaves the list while the scroll runs: it ends, not held.
    @Test func aRowThatLeavesOnTheWayEndsTheScroll() {
        let host = Host()
        var results: [PagedListScrollResult] = []
        host.control.scrollTo(150, at: .top, animated: true) { results.append($0) }
        host.controller.update(items: (0 ..< 200).filter { $0 != 150 }.map { Row(id: $0) }, edge: .end)
        host.settle()
        #expect(results == [.notHeld])
        #expect(!host.controller.isSeeking)
    }
}
#endif
