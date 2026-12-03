#if DEBUG && os(iOS)
@testable import CmuxMobileFeed
import CoreGraphics
import Testing
import UIKit

/// The shift probe credits a decelerating callback's move as the scroll's only when UIKit's deceleration
/// step set the offset (``FeedShiftProbe/isDecelerationStep(_:)``): any other set while the list
/// decelerates (the list's own, or UIKit's for a content change) is judged on screen, so a set that moves
/// the rows mid-fling shows as a shift instead of passing as scroll.
@MainActor @Suite(.serialized) struct FeedShiftDecelerationStepTests {
    typealias Kind = FeedShiftProbe.FrameKind

    /// The probe, the list's callback, UIKit's notify chain, its setters, the list's DEBUG setter, then the step.
    @Test func uikitsStepIsTheDecelerations() {
        let kinds: [Kind] = [.list, .list, .other, .notify, .notify, .notify, .other, .other, .setter, .setter, .step, .step, .other]
        #expect(FeedShiftProbe.isDecelerationStep(kinds))
    }

    /// The list sets the offset (an apply's table update, a nudge from its own scroll callback) while UIKit
    /// decelerates, with the step further out on the stack: the list's, not the step's.
    @Test func aSetFromTheListIsNotTheStep() {
        let kinds: [Kind] = [.list, .list, .notify, .notify, .other, .setter, .setter, .list, .list, .other, .notify, .other, .setter, .step]
        #expect(!FeedShiftProbe.isDecelerationStep(kinds))
    }

    /// UIKit's own set for a content change (a table update, a layout pass) with no step on the stack.
    @Test func uikitsOtherSetsAreNotTheStep() {
        #expect(!FeedShiftProbe.isDecelerationStep([.list, .notify, .other, .other, .other, .other]))
        #expect(!FeedShiftProbe.isDecelerationStep([.list, .list, .other]))
    }

    @Test func framesAreNamedByKind() {
        #expect(FeedShiftProbe.kind(of: "UIKitCore -[UIScrollView _smoothScrollSyncWithUpdateTime:]") == .step)
        #expect(FeedShiftProbe.kind(of: "UIKitCore -[UIScrollView _smoothScrollWithUpdateTime:]") == .step)
        #expect(FeedShiftProbe.kind(of: "UIKitCore -[UITableView _notifyDidScroll]") == .notify)
        #expect(FeedShiftProbe.kind(of: "CmuxMobileApp.debug.dylib $s14CmuxMobileFeed0C14CollectionViewC13contentOffsetSo7CGPointVvs") == .setter)
        #expect(FeedShiftProbe.kind(of: "CmuxMobileApp.debug.dylib $s14CmuxMobileFeed0C14ListControllerC19scrollViewDidScrollyySo08UIScrollG0CF") == .list)
        #expect(FeedShiftProbe.kind(of: "UIKitCore -[UITableView _updateVisibleCellsNow:]") == .other)
        // The Feed on PagedList: the model hears the offset by key-value observing it, and PagedList's own setter
        // sits between UIKit's and its caller.
        #expect(FeedShiftProbe.kind(of: "Foundation NSKeyValueNotifyObserver") == .notify)
        #expect(FeedShiftProbe.kind(of: "CmuxMobileApp.debug.dylib $s16CmuxMobileDesign23PagedListCollectionViewC13contentOffsetSo7CGPointVvs") == .setter)
    }

    /// On PagedList: UIKit's step sets the offset through PagedList's setter, and the model hears it by key-value
    /// observing: the step's move. PagedList putting the reader back (its controller) is not.
    @Test func aStepHeardByKeyValueObservingIsTheScrolls() {
        #expect(FeedShiftProbe.isDecelerationStep([.list, .other, .notify, .other, .setter, .other, .step]))
        #expect(!FeedShiftProbe.isDecelerationStep([.list, .other, .notify, .other, .setter, .list, .other, .step]))
    }

    /// A 13 pt set mid-deceleration with no content change: the rows move 13 pt more than the step's 8 on
    /// screen. Credited as the step's alone, the frame reads a 13 pt shift.
    @Test func aThirteenPointSetMidDecelerationIsAShift() {
        let step = FeedShiftProbe.decelerationCredit(move: 8, step: true)
        let nudge = FeedShiftProbe.decelerationCredit(move: 13, step: false)
        let explained = step.explained + nudge.explained
        #expect(explained == 8)
        #expect(step.unexplained + nudge.unexplained == 13)
        // The read row moved with the whole offset (21 pt up on screen); the scroll explains 8 of it.
        let shift = FeedShiftFinger.shift(screenMove: -(8 + 13), scrollOnScreen: -explained)
        #expect(abs(shift - 13) < 0.01)
        // Without the nudge, the step's move is the scroll's: no shift.
        #expect(FeedShiftFinger.shift(screenMove: -8, scrollOnScreen: -step.explained) < 0.01)
    }

    /// On a real table: a set the table's delegate makes from inside a scroll callback (as the list nudging
    /// the offset while UIKit scrolls it) is named the delegate's code, never UIKit's step, and so is the set
    /// that called it. Synchronous, with no window or animation: nothing here waits, so it cannot interleave
    /// with another suite's list on the main actor. (A real deceleration needs a finger: the fleet's Fling and
    /// RestAfterFling cases read its steps, and fail if they stopped reading as the step, every decelerating
    /// move then unexplained.)
    @Test func aSetFromInsideAScrollCallbackIsNotTheStep() {
        let table = UITableView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), style: .plain)
        let rows = Rows()
        table.dataSource = rows
        table.delegate = rows
        table.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        table.layoutIfNeeded()
        rows.nudgeAt = 1
        table.contentOffset.y = 400
        let summary = "outer step \(rows.steps) outer other \(rows.others) nested \(rows.nested)"
        #expect(rows.steps == 0 && rows.others == 1, "the code's own set read as UIKit's step: \(summary)")
        #expect(rows.nested == [false], "the delegate's own set read as UIKit's step: \(summary)")
        #expect(abs(table.contentOffset.y - 413) < 0.5)
    }

    @MainActor final class Rows: NSObject, UITableViewDataSource, UITableViewDelegate {
        var steps = 0
        var others = 0
        var nested: [Bool] = []
        var nudgeAt = -1
        private var callbacks = 0
        private var nudging = false

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 400 }
        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
            cell.textLabel?.text = "row \(indexPath.row)"
            return cell
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let step = FeedShiftProbe.shared.isStep(Thread.callStackReturnAddresses.prefix(64).map(\.uintValue))
            if nudging {
                nested.append(step)
                return
            }
            if step { steps += 1 } else { others += 1 }
            callbacks += 1
            if callbacks == nudgeAt {
                nudging = true
                scrollView.contentOffset.y += 13
                nudging = false
            }
        }
    }
}
#endif
