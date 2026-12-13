#if os(iOS) && DEBUG
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign
import Foundation
import SwiftUI
import Testing
import UIKit

/// SH-11b (gap audit B at a32235c8, L7): the Subagents list (Session > Subagents) was a SwiftUI
/// `List`, which keeps its content offset when a row is inserted above the rows on screen: a
/// subagent started under a parent above the reader pushed every row they read down by a row
/// (about 52 pt). The viewport principle: a row arriving off screen moves nothing on screen.
@MainActor
@Suite(.serialized) struct SubagentsListShiftTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    /// 60 subagents, 20 trees 3 deep (r, r-b, r-b-c), finished, so the rows hold still.
    static func nested60() -> AgentChatStore {
        let store = AgentChatStore(source: SubagentListsCoalesceTests.Silent())
        store.nextFrame = nil
        for tree in 0..<20 {
            let chain: [(id: String, parent: String?)] = [("r\(tree)", nil), ("r\(tree)-b", "r\(tree)"), ("r\(tree)-b-c", "r\(tree)-b")]
            for (id, parent) in chain {
                store.apply(.subagent(AgentSubagentChange(id: id, parent: parent, name: id, task: "task \(id)",
                                                          state: .completed, at: Self.at)))
            }
        }
        return store
    }

    /// About one display frame: the main actor is let go (SwiftUI's updates land on it), then the
    /// window is laid out.
    static func frame(_ window: UIWindow) async {
        try? await Task.sleep(for: .milliseconds(16))
        window.layoutIfNeeded()
        CATransaction.flush()
    }

    static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for sub in view.subviews { if let list = collectionView(in: sub) { return list } }
        return nil
    }

    /// Row `item`'s top in window coordinates.
    static func top(_ list: UICollectionView, _ item: Int) -> CGFloat? {
        guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
        return list.convert(attributes.frame.origin, to: nil).y
    }

    @Test func aSubagentStartedAboveTheReaderMovesNothingTheyRead() async throws {
        let store = Self.nested60()
        let host = UIHostingController(rootView: NavigationStack {
            SubagentsScreen(store: store, surface: AgentChatSurface())
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var list: UICollectionView?
        for _ in 0..<60 {
            await Self.frame(window)
            list = Self.collectionView(in: host.view)
            if let list, list.numberOfSections > 0, list.numberOfItems(inSection: 0) >= 60 { break }
        }
        let rows = try #require(list, "the Subagents list draws a collection view")
        try #require(rows.numberOfItems(inSection: 0) >= 60, "the list shows the 60 subagents")

        // The person scrolls to the middle of the list (rows 30 and on) and lets go.
        (rows as? PagedListCollectionView)?.tracksInTests = true
        for _ in 0..<3 {
            let row30 = try #require(rows.layoutAttributesForItem(at: IndexPath(item: 30, section: 0))?.frame.minY)
            rows.contentOffset.y = row30 - rows.adjustedContentInset.top
            await Self.frame(window)
        }
        (rows as? PagedListCollectionView)?.tracksInTests = false
        for _ in 0..<10 { await Self.frame(window) }
        let read = 34
        let visible = rows.indexPathsForVisibleItems.map(\.item)
        try #require(visible.contains(read), "row \(read) is on screen (visible: \(visible.sorted()))")
        try #require(!visible.contains(12), "the insert's place (row 12) is above the screen (visible: \(visible.sorted()))")
        let before = try #require(Self.top(rows, read))

        // A subagent starts under r3-b, far above the reader: it is drawn after r3-b-c (row 12).
        store.apply(.subagent(AgentSubagentChange(id: "r3-b-d", parent: "r3-b", name: "r3-b-d", task: "task r3-b-d",
                                                  state: .running, at: Self.at)))
        var worst: CGFloat = 0
        for _ in 0..<30 {
            await Self.frame(window)
            if rows.numberOfItems(inSection: 0) >= 61, let now = Self.top(rows, read + 1) {
                worst = max(worst, abs(now - before))
            }
        }
        try #require(rows.numberOfItems(inSection: 0) >= 61, "the new subagent is listed")
        let after = try #require(Self.top(rows, read + 1), "the row being read is laid out")
        // The new row's height: the old List's was 82 pt (its shift on base), the rows keep it.
        let height = rows.layoutAttributesForItem(at: IndexPath(item: 12, section: 0))?.frame.height ?? -1
        let note = "row \(read) (now \(read + 1)) moved \(after - before) pt; worst \(worst) pt; the new row is \(height) pt"
        print("SUBAGENTS-SHIFT \(note)")
        Attachment.record(note, named: "subagents-shift.txt")
        #expect(height >= 52 && height < 200, "the new row is a full row (\(height) pt)")
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a subagent started above it")
        #expect(worst <= 0.5, "the row being read moved up to \(worst) pt in a frame")
    }
}
#endif
