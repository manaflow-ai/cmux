#if os(iOS) && DEBUG
import CmuxMobileModel
@testable import CmuxMobileDesign
@testable import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
import UIKit

/// SH-11 (the viewport principle) on New Task > Drafts: the list was a SwiftUI `List`, which keeps
/// its content offset when a row is inserted above the rows on screen, so a draft saved while the
/// list was open (a refused task comes back to it) pushed every row the person read down by a
/// row. Only API the base had too, so this suite runs red there.
@MainActor
@Suite(.serialized) struct TaskDraftsListShiftTests {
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

    static func top(_ list: UICollectionView, _ item: Int) -> CGFloat? {
        guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
        return list.convert(attributes.frame.origin, to: nil).y
    }

    /// The sheet slides up with its rows, as the `List` it replaced did: its first layout pass,
    /// before any task or run loop turn, draws the drafts, never "Loading drafts…" (the first
    /// page is the drafts the store holds, `TaskDraftsListSource.firstPageNow()`).
    @Test func theSheetsFirstLayoutPassShowsTheRowsWithNoLoadingState() throws {
        let defaults = try #require(UserDefaults(suiteName: "drafts.first.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: MockWorkspaceCreationBackend(latency: .zero),
                                       defaults: defaults, taskDrafts: TaskDraftStore(directory: nil))
        for index in 0..<40 {
            creator.taskDrafts.save(TaskDraft(prompt: "Saved task \(index)", picks: [TaskAgentPick(harness: "claude")]),
                                    now: Date(timeIntervalSince1970: 1_000 + Double(index)))
        }
        let host = UIHostingController(rootView: TaskComposerDraftsSheet(creator: creator, macName: "Mac Studio"))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // One layout pass: no await, so no task (the list's own first read) has run.
        window.layoutIfNeeded()
        #expect(Self.view(in: host.view, identifier: "drafts.loading") == nil, "the first frame shows the loading state")
        #expect(Self.view(in: host.view, identifier: "taskComposer.draftsList.loading") == nil, "the first frame shows the list's loading state")
        let list = try #require(Self.collectionView(in: host.view), "the first layout pass draws the list, not a loading state")
        let items = (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
        #expect(items >= 40, "the first layout pass lists the 40 drafts: \(items)")
    }

    static func view(in view: UIView, identifier: String) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for sub in view.subviews { if let found = Self.view(in: sub, identifier: identifier) { return found } }
        return nil
    }

    @Test func aDraftSavedWhileTheListIsOpenMovesNothingTheyRead() async throws {
        let defaults = try #require(UserDefaults(suiteName: "drafts.shift.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: MockWorkspaceCreationBackend(latency: .zero),
                                       defaults: defaults, taskDrafts: TaskDraftStore(directory: nil))
        for index in 0..<40 {
            creator.taskDrafts.save(TaskDraft(prompt: "Saved task \(index)", picks: [TaskAgentPick(harness: "claude")]),
                                    now: Date(timeIntervalSince1970: 1_000 + Double(index)))
        }
        let host = UIHostingController(rootView: TaskComposerDraftsSheet(creator: creator, macName: "Mac Studio"))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var list: UICollectionView?
        for _ in 0..<60 {
            await Self.frame(window)
            list = Self.collectionView(in: host.view)
            if let list, list.numberOfSections > 0, list.numberOfItems(inSection: 0) >= 40 { break }
        }
        let rows = try #require(list, "the drafts list draws a collection view")
        try #require(rows.numberOfItems(inSection: 0) >= 40, "the list shows the 40 drafts")

        // The person scrolls to the middle (row 20 at the top) and lets go.
        (rows as? PagedListCollectionView)?.tracksInTests = true
        for _ in 0..<3 {
            let row20 = try #require(rows.layoutAttributesForItem(at: IndexPath(item: 20, section: 0))?.frame.minY)
            rows.contentOffset.y = row20 - rows.adjustedContentInset.top
            await Self.frame(window)
        }
        (rows as? PagedListCollectionView)?.tracksInTests = false
        for _ in 0..<10 { await Self.frame(window) }
        let read = 23
        let visible = rows.indexPathsForVisibleItems.map(\.item)
        try #require(visible.contains(read), "row \(read) is on screen (visible: \(visible.sorted()))")
        try #require(!visible.contains(0), "the top of the list is above the screen (visible: \(visible.sorted()))")
        let before = try #require(Self.top(rows, read))

        // A refused task comes back to the drafts: it lists first, far above the reader.
        creator.taskDrafts.save(TaskDraft(prompt: "Came back", picks: [TaskAgentPick(harness: "codex")]),
                                now: Date(timeIntervalSince1970: 5_000))
        var worst: CGFloat = 0
        for _ in 0..<30 {
            await Self.frame(window)
            if rows.numberOfItems(inSection: 0) >= 41, let now = Self.top(rows, read + 1) {
                worst = max(worst, abs(now - before))
            }
        }
        try #require(rows.numberOfItems(inSection: 0) >= 41, "the saved draft is listed")
        let after = try #require(Self.top(rows, read + 1), "the row being read is laid out")
        let note = "row \(read) (now \(read + 1)) moved \(after - before) pt; worst \(worst) pt"
        print("DRAFTS-SHIFT \(note)")
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a draft was saved above it")
        #expect(worst <= 0.5, "the row being read moved \(worst) pt in some frame")
    }
}
#endif
