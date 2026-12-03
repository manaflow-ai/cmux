#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Scratch (not for merge): PagedListTopEdgeTests' banner test alone, to run on base.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListTopEdgeTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }
    }

    /// The list keeps the screen's top safe area, its bars and a banner the screen puts over it
    /// (`safeAreaInset`, as `cmuxMobileBanner`): the first row shows right under them, none covered.
    /// Both hostings: the plain list, and the host a newest-rows indicator brings. (A first version of
    /// the I9-3 fix put the list under the bars, and a banner then covered the first row.)
    @Test(arguments: zip([false, true, false, true], [false, false, true, true]))
    func aBannerAndTheBarsCoverNoRow(indicator: Bool, banner: Bool) async throws {
        let rows = (0 ..< 40).map { Row(id: $0) }
        let list = PagedList(direction: .down, items: rows, phase: .loaded, edge: .end, loadMore: {}, retry: {}) { row in
            RowView(row: row)
        } empty: {
            EmptyView()
        }
        let shown = indicator ? list.pagedNewestIndicator { newest in PagedListNewestPill(newest, direction: .down) } : list
        let bannerHeight: CGFloat = banner ? 50 : 0
        let host = UIHostingController(rootView: NavigationStack {
            shown
                .safeAreaInset(edge: .top, spacing: 0) {
                    if banner { Color.orange.frame(height: bannerHeight) }
                }
                .navigationTitle("Home")
                .navigationBarTitleDisplayMode(.inline)
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Until the list has drawn, the bars and the banner reached its inset, and its first row
        // stands still for two frames.
        var found: PagedListCollectionView?
        var lastTop: CGFloat?
        for _ in 0 ..< 120 {
            try? await Task.sleep(for: .milliseconds(16))
            window.layoutIfNeeded()
            CATransaction.flush()
            found = Self.list(in: host.view)
            guard let found, found.numberOfSections > 0, found.adjustedContentInset.top > 0,
                  let first = found.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)) else { continue }
            let top = found.convert(first.frame.origin, to: nil).y
            if let lastTop, abs(top - lastTop) < 0.01 { break }
            lastTop = top
        }
        let collection = try #require(found, "the PagedList draws its collection view")
        let navigationBar = try #require(Self.navigationBar(in: window), "the screen has a navigation bar")
        let bar = navigationBar.convert(navigationBar.bounds, to: nil).maxY
        #expect(bar > 40, "the navigation bar ends at \(bar) pt")
        // The first row shows right under the bar (and the banner).
        let first = try #require(collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        let firstTop = collection.convert(first.frame.origin, to: nil).y
        // Where each part of the top edge stood (frame, safe area, insets, offset), for a failure.
        let frameTop = collection.convert(CGPoint.zero, to: nil).y
        let dump = "listFrameTop=\(frameTop) listHeight=\(collection.bounds.height) safeTop=\(collection.safeAreaInsets.top) "
            + "contentInsetTop=\(collection.contentInset.top) adjustedTop=\(collection.adjustedContentInset.top) "
            + "offsetY=\(collection.contentOffset.y) insetBehavior=\(collection.contentInsetAdjustmentBehavior.rawValue) "
            + "hostSafeTop=\(host.view.safeAreaInsets.top) barMaxY=\(bar) barHeight=\(navigationBar.bounds.height) firstRowY=\(firstTop)"
        #expect(abs(firstTop - (bar + bannerHeight)) <= 0.5, "the first row's top is at \(firstTop), the bar and banner end at \(bar + bannerHeight): \(dump)")
    }

    private static func navigationBar(in view: UIView) -> UINavigationBar? {
        if let bar = view as? UINavigationBar, !bar.isHidden { return bar }
        for sub in view.subviews { if let bar = navigationBar(in: sub) { return bar } }
        return nil
    }

    private static func list(in view: UIView) -> PagedListCollectionView? {
        if let list = view as? PagedListCollectionView { return list }
        for sub in view.subviews { if let list = list(in: sub) { return list } }
        return nil
    }
}
#endif
