#if os(iOS) && DEBUG
import CmuxMobileModel
@testable import CmuxMobileDesign
@testable import CmuxMobileWorkspaces
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit

/// SH-11 on Move Tab to Workspace…: the picker was a SwiftUI `List`, which keeps its content
/// offset when a row is inserted above the rows on screen, so a workspace opened on the Mac while
/// the sheet was open (it lists first) pushed every row the person read down by a row. Only API
/// the base had too, so this suite runs red there.
@MainActor
@Suite(.serialized) struct WorkspacePickerShiftTests {
    @MainActor @Observable final class Holder {
        var all: [Workspace]
        init(_ count: Int) { all = (0..<count).map(Self.make) }
        static func make(_ index: Int) -> Workspace {
            Workspace(id: "ws-\(index)", macID: "mac-1", title: "Workspace \(index)", directory: "~/Development/project-\(index)",
                      tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000))
        }
    }

    /// The sheet as the tab menu shows it: the other workspaces read from an observed store.
    struct Sheet: View {
        let holder: Holder
        var body: some View {
            WorkspacePicker(tab: WorkspaceTab(id: "t-1", kind: .terminal, title: "zsh"), workspaces: holder.all) { _ in }
        }
    }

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
    /// before any task or run loop turn, draws the workspaces, never the list's loading state
    /// (the first page is on hand, `WorkspacePickerSource.firstPageNow()`).
    @Test func theSheetsFirstLayoutPassDrawsTheRows() throws {
        let holder = Holder(40)
        let host = UIHostingController(rootView: Sheet(holder: holder))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // One layout pass: no await, so no task (the list's own first read) has run.
        window.layoutIfNeeded()
        let list = try #require(Self.collectionView(in: host.view), "the first layout pass draws the list, not a loading state")
        let items = (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
        #expect(items >= 40, "the first layout pass lists the 40 workspaces: \(items)")
    }

    @Test func aWorkspaceOpenedAboveTheReaderMovesNothingTheyRead() async throws {
        let holder = Holder(40)
        let host = UIHostingController(rootView: Sheet(holder: holder))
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
        let rows = try #require(list, "the picker draws a collection view")
        try #require(rows.numberOfItems(inSection: 0) >= 40, "the picker shows the 40 workspaces")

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

        // A workspace opens on the Mac: it lists first, far above the reader.
        holder.all.insert(Holder.make(99), at: 0)
        var worst: CGFloat = 0
        for _ in 0..<30 {
            await Self.frame(window)
            if rows.numberOfItems(inSection: 0) >= 41, let now = Self.top(rows, read + 1) {
                worst = max(worst, abs(now - before))
            }
        }
        try #require(rows.numberOfItems(inSection: 0) >= 41, "the new workspace is listed")
        let after = try #require(Self.top(rows, read + 1), "the row being read is laid out")
        let note = "row \(read) (now \(read + 1)) moved \(after - before) pt; worst \(worst) pt"
        print("PICKER-SHIFT \(note)")
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a workspace opened above it")
        #expect(worst <= 0.5, "the row being read moved \(worst) pt in some frame")
    }
}
#endif
