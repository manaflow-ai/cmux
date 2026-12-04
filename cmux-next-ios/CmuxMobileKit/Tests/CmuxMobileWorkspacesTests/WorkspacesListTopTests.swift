#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list at its top keeps its top: through the bar above it growing and shrinking
/// back (the search drawer showing for a menu or an alert, then tucking) and when it opens, at every
/// text size. The PagedList port of the list broke both (fleet captures c688996b vs 9f36c0d0: the
/// list ended a drawer's height down after menus, alerts and toasts, and opened past the Needs You
/// title at extra-small text; lib-requests I7-8). The page is built as the shell builds it.
@MainActor
@Suite(.serialized) struct WorkspacesListTopTests {
    struct Page: View {
        let store: AppStore
        let creator: WorkspaceCreator

        var body: some View {
            NavigationStack {
                WorkspacesList(store: store, creator: creator, open: { _ in })
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Settles with the main actor free, so the list's own main-actor work (its applies, the search
    /// drawer's tuck) runs as it does in the app.
    private func idle(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds))
        settle(0.01)
    }

    private static func find<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let match = view as? V { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    private func host(category: UIContentSizeCategory? = nil, extraRows: Int = 0) async throws -> (UIWindow, UICollectionView) {
        let store = AppStore.mock()
        if extraRows > 0 {
            let template = try #require(store.activeWorkspaces.first)
            let extra = (0..<extraRows).map { index in
                Workspace(id: "top-w\(index)", macID: template.macID, title: "agent \(index)", directory: "~/p\(index)",
                          branch: "main", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000_000 - Double(index)))
            }
            store.replaceWorkspaces(macID: template.macID,
                                    with: store.workspaces.filter { $0.macID == template.macID } + extra)
        }
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if let category { window.traitOverrides.preferredContentSizeCategory = category }
        window.rootViewController = UIHostingController(rootView: Page(store: store, creator: creator))
        window.makeKeyAndVisible()
        try await idle(1.0)
        let list = try #require(Self.find(WorkspacesCollectionView.self, in: window), "no Workspaces list in the page")
        return (window, list)
    }

    /// nil at the list's top, else where it is.
    private func offTop(_ list: UICollectionView) -> String? {
        list.layoutIfNeeded()
        let top = -list.adjustedContentInset.top
        return abs(list.contentOffset.y - top) <= 1 ? nil
            : "offset \(list.contentOffset.y), top \(top) (content \(list.contentSize.height), bounds \(list.bounds.height))"
    }

    @Test(arguments: [UIContentSizeCategory.extraSmall, .large, .accessibilityExtraExtraExtraLarge])
    func theListOpensAtItsTop(category: UIContentSizeCategory) async throws {
        let (window, list) = try await host(category: category)
        defer { window.isHidden = true }
        #expect(offTop(list) == nil, "opened off its top: \(offTop(list) ?? "")")
    }

    @Test(arguments: [0, 60])
    func theListStaysAtItsTopThroughTheBarGrowingAndShrinking(extraRows: Int) async throws {
        let (window, list) = try await host(extraRows: extraRows)
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController)
        #expect(offTop(list) == nil, "not at the top after launch: \(offTop(list) ?? "")")
        root.additionalSafeAreaInsets.top = 52
        try await idle(0.3)
        #expect(offTop(list) == nil, "not at the top with the bar grown: \(offTop(list) ?? "")")
        root.additionalSafeAreaInsets.top = 0
        try await idle(0.3)
        #expect(offTop(list) == nil, "not at the top with the bar back: \(offTop(list) ?? "")")
    }
}
#endif
