#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// The "N new" pill's jump ends with the newest row flush at the top, and its count clears only once
/// the top holds through a layout pass. In Aziz's recording (2026-11-28) 2 of 4 taps stopped 454 and
/// about 669 pt short with the pill gone: the jump called itself landed the moment the offset touched
/// the top, and UIKit then moved the offset down as it measured tall rows it had only estimated.
@MainActor @Suite(.serialized) struct FeedJumpLandingTests {
    /// A tall event (a long body, as a phone's asks and code cards are), one chat each so none stack.
    static func item(_ id: String, ago: Double) -> FeedItem {
        let body = (0..<14).map { "Paragraph \($0) of \(id): the agent ran the suite again and wrote down what changed." }
            .joined(separator: "\n\n")
        return FeedItem(id: id, kind: .finished, workspaceID: "w-\(id)", tabID: "t-\(id)", agentName: "Codex", harness: "codex",
                        workspaceTitle: "cmux", markdown: body, quote: nil, createdAt: Date(timeIntervalSince1970: 1_000_000 - ago))
    }

    @MainActor final class Rig {
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(),
                                      control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        var items: [FeedItem]
        var table: UITableView { list.collectionView! }
        var top: CGFloat { -table.adjustedContentInset.top }
        /// How far the list is from its top.
        var below: CGFloat { table.contentOffset.y - top }

        init(rows: Int) async {
            items = (0..<rows).map { FeedJumpLandingTests.item("e\($0)", ago: Double($0)) }
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            await show()
        }

        func show() async {
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
            await FeedVisibleRowsTests.settle(window, list, rows: items.count)
        }

        /// The reader far down, three new tall rows above them (the pill says 3).
        static func deepWithNewAbove() async throws -> Rig {
            let rig = await Rig(rows: 80)
            rig.list.scrollTo(id: "e60", animated: false)
            await rig.show()
            rig.items = (0..<3).map { FeedJumpLandingTests.item("new\($0)", ago: -Double($0 + 1)) } + rig.items
            await rig.show()
            try #require(rig.below > 5_000, "the reader is not far down: \(Int(rig.below)) pt")
            try #require(rig.list.control.newAbove == 3, "the pill counts \(rig.list.control.newAbove), not the 3 rows above")
            return rig
        }

        /// The newest row's top on screen, under the header: 0 when it is flush at the top.
        var newestRowGap: CGFloat {
            let header = table.rectForRow(at: IndexPath(row: 0, section: 0)).height
            return table.rectForRow(at: IndexPath(row: 0, section: 1)).minY - (table.contentOffset.y + table.adjustedContentInset.top) - header
        }

        func close() { window.isHidden = true }
    }

    /// The jump's last frame reaches the top, and the layout after it moves the offset down (UIKit
    /// keeping the rows it showed in place as it measures the ones above): the jump still lands at
    /// the top, and the pill keeps its count until it does.
    @Test func aJumpMovedOffTheTopAfterTouchingItLandsThereBeforeThePillGoes() async throws {
        let rig = try await Rig.deepWithNewAbove()
        defer { rig.close() }
        let table = rig.table, control = rig.list.control
        rig.list.scrollToTop(animated: true)
        #expect(control.jumpingToTop)
        table.contentOffset.y = rig.top
        #expect(control.jumpingToTop, "touching the top ended the jump before the top held")
        #expect(control.newAbove == 3, "touching the top cleared the pill's count before the top held")
        table.contentOffset.y = rig.top + 454
        rig.list.scrollViewDidEndScrollingAnimation(table)
        #expect(abs(rig.below) <= 0.5, "the jump ended \(Int(rig.below)) pt below the top")
        #expect(!control.jumpingToTop, "the jump did not end at the top")
        #expect(control.newAbove == 0, "the pill still counts \(control.newAbove) at the top")
        rig.window.layoutIfNeeded()
        #expect(abs(rig.below) <= 0.5, "a layout pass moved the landed list \(Int(rig.below)) pt off the top")
        #expect(abs(rig.newestRowGap) <= 0.5, "the newest row sits \(Int(rig.newestRowGap)) pt from the top")
    }

    /// A top that never holds (every time the offset reaches it, something moves it 300 pt down, as
    /// UIKit does while it measures tall rows above): the jump gives up after its tries, where it was
    /// left, with the pill still counting. Without the bound it would try again on every pass for good.
    @Test func aJumpWhoseTopNeverHoldsGivesUpWithThePillUp() async throws {
        let rig = try await Rig.deepWithNewAbove()
        defer { rig.close() }
        let table = rig.table, control = rig.list.control, top = rig.top
        var pushes = 0
        let push = table.observe(\.contentOffset, options: [.new]) { table, _ in
            MainActor.assumeIsolated {
                guard abs(table.contentOffset.y - top) <= 0.25 else { return }
                pushes += 1
                table.contentOffset.y = top + 300
            }
        }
        rig.list.scrollToTop(animated: false)
        // Each landing that does not hold tries again on a later pass of the run loop.
        let deadline = Date().addingTimeInterval(5)
        while control.jumpingToTop, Date() < deadline { try? await Task.sleep(for: .milliseconds(16)) }
        let stillJumping = control.jumpingToTop
        push.invalidate()
        #expect(!stillJumping, "the jump still tried to land after \(pushes) pushes off the top")
        #expect(pushes >= FeedListController.landingPasses * FeedListController.landingTryLimit,
                "the jump gave up after \(pushes) pushes, before \(FeedListController.landingTryLimit) tries of \(FeedListController.landingPasses) passes")
        #expect(control.newAbove == 3, "the pill counts \(control.newAbove) with the list \(Int(rig.below)) pt below the top")
        // Where the last push left it (UIKit may move it a little as it measures the rows there): well off the top.
        #expect(rig.below > 100, "the jump stopped \(Int(rig.below)) pt below the top, not where the last push left it")
    }

    /// A finger resting on the list since before the tap, and a top that does not hold: the landing's
    /// next check finds the finger down and stops the jump where it is, the pill still counting. Left
    /// armed, the jump waited for the next commit, and the person's next tap on a row only stopped it.
    @Test func aFingerRestingOnTheListStopsAJumpWhoseTopDidNotHold() async throws {
        let rig = try await Rig.deepWithNewAbove()
        defer { rig.close() }
        let table = rig.table, control = rig.list.control, top = rig.top
        rig.list.fingerOnList = { _ in true }
        let push = table.observe(\.contentOffset, options: [.new]) { table, _ in
            MainActor.assumeIsolated {
                if abs(table.contentOffset.y - top) <= 0.25 { table.contentOffset.y = top + 300 }
            }
        }
        rig.list.scrollToTop(animated: false)
        let deadline = Date().addingTimeInterval(2)
        while control.jumpingToTop, Date() < deadline { try? await Task.sleep(for: .milliseconds(16)) }
        let stillJumping = control.jumpingToTop
        push.invalidate()
        #expect(!stillJumping, "the jump stayed armed under the resting finger")
        #expect(control.newAbove == 3, "the pill counts \(control.newAbove) with the list \(Int(rig.below)) pt below the top")
        #expect(rig.below > 100, "the jump moved the list to \(Int(rig.below)) pt below the top under the finger")
    }

    /// The estimate's cost (review round 2, L6): microseconds a call, best of 5 sweeps over every row,
    /// and how many estimates one batch update asks and how long it takes. Prints `FEEDEST` lines.
    @Test(arguments: [80, 400, 1000]) func theEstimateIsALookup(rows: Int) async throws {
        let rig = await Rig(rows: rows)
        defer { rig.close() }
        let table = rig.table
        let paths = (0..<rows).map { IndexPath(row: $0, section: 1) }
        let delegate: any UITableViewDelegate = rig.list
        var perCall = Double.infinity
        for _ in 0..<5 {
            let start = CACurrentMediaTime()
            for path in paths { _ = delegate.tableView?(table, estimatedHeightForRowAt: path) }
            perCall = min(perCall, (CACurrentMediaTime() - start) / Double(rows))
        }
        var batches: [Double] = [], calls: [Int] = []
        for _ in 0..<5 {
            let asked = rig.list.estimateQueries
            let start = CACurrentMediaTime()
            UIView.performWithoutAnimation { table.performBatchUpdates(nil) }
            batches.append(CACurrentMediaTime() - start)
            calls.append(rig.list.estimateQueries - asked)
        }
        let asked = rig.list.estimateQueries
        rig.items.insert(FeedJumpLandingTests.item("arrival", ago: -1), at: 0)
        await rig.show()
        let arrival = rig.list.estimateQueries - asked
        let median = batches.sorted()[batches.count / 2]
        print(String(format: "FEEDEST rows=%d perCall=%.2fus batchMedian=%.3fms batchMax=%.3fms batchCalls=%@ arrivalCalls=%d",
                     rows, perCall * 1e6, median * 1e3, (batches.max() ?? 0) * 1e3, calls.map(String.init).joined(separator: ","), arrival))
        #expect(perCall * 1e6 < 50, "one estimate took \(perCall * 1e6) µs")
    }

    /// Reduce Motion (an immediate jump): at the top at once, and still there after the list settles.
    @Test func anImmediateJumpLandsAtTheTopAndHoldsThroughLayout() async throws {
        let rig = try await Rig.deepWithNewAbove()
        defer { rig.close() }
        rig.list.scrollToTop(animated: false)
        #expect(abs(rig.below) <= 0.5, "the jump ended \(Int(rig.below)) pt below the top")
        #expect(!rig.list.control.jumpingToTop)
        #expect(rig.list.control.newAbove == 0)
        await rig.show()
        #expect(abs(rig.below) <= 0.5, "the settled list is \(Int(rig.below)) pt below the top")
        #expect(abs(rig.newestRowGap) <= 0.5, "the newest row sits \(Int(rig.newestRowGap)) pt from the top")
    }

    /// Rows that arrive while the list jumps keep it aimed at the top: it lands there, the pill gone.
    @Test func rowsArrivingDuringTheJumpKeepItAimedAtTheTop() async throws {
        let rig = try await Rig.deepWithNewAbove()
        defer { rig.close() }
        rig.list.scrollToTop(animated: true)
        rig.items = (3..<5).map { FeedJumpLandingTests.item("new\($0)", ago: -Double($0 + 1)) } + rig.items
        await rig.show()
        let deadline = Date().addingTimeInterval(10)
        while rig.list.control.jumpingToTop, Date() < deadline { try? await Task.sleep(for: .milliseconds(16)) }
        await rig.show()
        #expect(!rig.list.control.jumpingToTop, "the jump never landed")
        #expect(abs(rig.below) <= 0.5, "the jump ended \(Int(rig.below)) pt below the top")
        #expect(rig.list.control.newAbove == 0, "the pill still counts \(rig.list.control.newAbove) at the top")
        #expect(abs(rig.newestRowGap) <= 0.5, "the newest row sits \(Int(rig.newestRowGap)) pt from the top")
    }

    /// The header and the rows above the reader keep their places after the table forgets their heights
    /// (a re-sort far below rebuilds the section): a jump up over them meets no 140 pt guess. Its red was
    /// the header's estimate (every row below it moved 130 pt); the next test covers the event rows'.
    @Test func rowsAboveTheReaderKeepTheirHeightsThroughARebuild() async throws {
        let rig = await Rig(rows: 80)
        defer { rig.close() }
        let table = rig.table
        // The rows on screen at the top: the table has measured them.
        let shown = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        let measured = shown.map { table.rectForRow(at: $0) }
        try #require(measured.count >= 2 && measured.allSatisfy { $0.height > 200 }, "rows are not tall: \(measured.map { Int($0.height) })")
        rig.list.scrollTo(id: "e60", animated: false)
        await rig.show()
        rig.items.swapAt(70, 72)
        await rig.show()
        for (indexPath, frame) in zip(shown, measured) {
            let row = indexPath.row, now = table.rectForRow(at: indexPath)
            #expect(abs(now.minY - frame.minY) <= 0.5 && abs(now.height - frame.height) <= 0.5,
                    "row \(row) was at \(Int(frame.minY)) (\(Int(frame.height)) tall), now at \(Int(now.minY)) (\(Int(now.height)) tall)")
        }
    }

    /// Event rows the table forgot come back at their own heights: after a re-sort far below, the table
    /// asks every row's estimate again, and the rows between the first and the reader add up as they did.
    /// The span leaves out the header and row 0, so only the event rows' estimate counts.
    @Test func eventRowsTheTableForgotKeepTheirHeights() async throws {
        let rig = await Rig(rows: 80)
        defer { rig.close() }
        let table = rig.table
        // Each row from the top down to the reader comes on screen, so the table measures it.
        for row in 0...60 {
            rig.list.scrollTo(id: "e\(row)", animated: false)
            rig.window.layoutIfNeeded()
        }
        await rig.show()
        let span = { table.rectForRow(at: IndexPath(row: 60, section: 1)).minY - table.rectForRow(at: IndexPath(row: 1, section: 1)).minY }
        let measured = span()
        try #require(measured > 59 * 200, "rows 1 to 59 are not tall: \(Int(measured)) pt")
        let asked = rig.list.estimateQueries
        rig.items.swapAt(70, 72)
        await rig.show()
        try #require(rig.list.estimateQueries > asked, "the re-sort asked no estimates, so the table forgot no row")
        // Within a pixel a row (the table may round each height it is given); a 140 pt guess is about 200 pt a row off.
        let pixel = 1 / max(1, rig.window.traitCollection.displayScale)
        #expect(abs(span() - measured) <= 59 * pixel, "rows 1 to 59 add up to \(Int(span())) pt after the table forgot them, \(Int(measured)) pt before")
    }
}
#endif
