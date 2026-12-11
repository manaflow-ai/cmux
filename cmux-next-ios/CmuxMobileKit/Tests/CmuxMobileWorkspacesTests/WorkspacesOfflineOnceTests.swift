#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces page with every Mac offline, built as the shell builds it: the list's
/// "Your Macs are offline" note is an item only over rows the phone kept. With none kept the
/// page's empty state says it alone (Aziz, TestFlight, 2026-12-04: "the banner is duplicated
/// twice": the note drew as the list's only item, under the "Offline · Retry" pill, and the empty
/// state drew again in the middle). WorkspacesOfflineOnceUITests checks what the person sees.
@MainActor
@Suite(.serialized) struct WorkspacesOfflineOnceTests {
    private func settle(_ seconds: TimeInterval = 0.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func find<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let match = view as? V { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    /// The page with every Mac of the mock team offline, keeping `rows` or nothing.
    private func page(keepingRows rows: Bool) throws -> (window: UIWindow, list: WorkspacesCollectionView) {
        let store = AppStore.mock()
        store.teams = store.teams.map { team in
            var team = team
            team.macs = team.macs.map { mac in var mac = mac; mac.isOnline = false; return mac }
            return team
        }
        if !rows { store.workspaces = [] }
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let controller = UIHostingController(rootView: NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { _ in })
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle()
        let list = try #require(Self.find(WorkspacesCollectionView.self, in: window), "no Workspaces list in the page")
        return (window, list)
    }

    private func items(_ list: WorkspacesCollectionView) -> Int {
        (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
    }

    @Test func nothingKeptLeavesTheNoteToThePage() throws {
        let page = try page(keepingRows: false)
        defer { page.window.isHidden = true }
        // The note was the list's only item.
        #expect(items(page.list) == 0, "the list shows \(items(page.list)) items (its note) with nothing kept")
    }

    @Test func rowsKeptPutTheNoteOverThem() throws {
        let page = try page(keepingRows: true)
        defer { page.window.isHidden = true }
        // The note's own section, one item, first; then each offline Mac's open fold.
        #expect(page.list.numberOfSections > 1)
        #expect(page.list.numberOfSections > 0 && page.list.numberOfItems(inSection: 0) == 1, "no note over the kept rows")
        #expect(items(page.list) > 1, "the offline Macs' rows show under the note")
    }
}
#endif
