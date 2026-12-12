#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The connection banner coming and going over the Workspaces list. The page is built as the shell
/// builds it (`Screens.swift`): the banner on the list inside its navigation stack.
///
/// - Below the top (gap audit A, SH-11): the rows the person reads stay where they are on screen.
/// - At the top (T40): the banner takes its own room, as on Home. It used to float over the list's
///   first line, and at the largest text sizes the pill covered the "Needs You" title and the first
///   name; now the first line slides down by the banner's slot, never under the banner, and back up
///   when it goes.
@MainActor
@Suite(.serialized) struct WorkspacesBannerReaderTests {
    @Observable final class Banner {
        var state: ConnectionBannerState?
    }

    struct Page: View {
        let store: AppStore
        let creator: WorkspaceCreator
        let banner: Banner

        var body: some View {
            NavigationStack {
                WorkspacesList(store: store, creator: creator, open: { _ in })
                    .cmuxMobileBanner(banner.state)
            }
        }
    }

    struct Host {
        let window: UIWindow
        let list: UICollectionView
        let banner: Banner
    }

    private func settle(_ seconds: TimeInterval = 0.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func host() throws -> Host {
        let store = AppStore.mock()
        // Enough workspaces to scroll well past the first screen.
        let template = try #require(store.activeWorkspaces.first)
        let extra = (0..<80).map { index in
            Workspace(id: "banner-w\(index)", macID: template.macID, title: "agent \(index)", directory: "~/p\(index)",
                      branch: "main", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000_000 - Double(index)))
        }
        store.replaceWorkspaces(macID: template.macID,
                                with: store.workspaces.filter { $0.macID == template.macID } + extra)
        let banner = Banner()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let controller = UIHostingController(rootView: Page(store: store, creator: creator, banner: banner))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle()
        let list = try #require(Self.find(WorkspacesCollectionView.self, in: window), "no Workspaces list in the page")
        return Host(window: window, list: list, banner: banner)
    }

    private static func find<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let match = view as? V { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    /// Each visible item's top in window coordinates, by index path.
    private func tops(_ host: Host) -> [IndexPath: CGFloat] {
        host.list.layoutIfNeeded()
        var tops: [IndexPath: CGFloat] = [:]
        for path in host.list.indexPathsForVisibleItems {
            guard let frame = host.list.layoutAttributesForItem(at: path)?.frame else { continue }
            tops[path] = host.list.convert(frame, to: host.window).minY
        }
        return tops
    }

    /// The first visible item's index path whose top is at or below `y` (window coordinates).
    private func reader(_ tops: [IndexPath: CGFloat], below y: CGFloat) -> IndexPath? {
        tops.filter { $0.value >= y - 0.5 }.min { $0.value < $1.value }?.key
    }

    private func expectStill(_ host: Host, reader: IndexPath, at top: CGFloat, _ step: String) {
        let now = tops(host)[reader]
        #expect(now.map { abs($0 - top) <= 0.5 } == true,
                "\(step): the row being read moved from \(top) to \(now.map { "\($0)" } ?? "off screen") pt")
    }

    @Test func theBannerTakesItsRoomAtTheTopAndGivesItBack() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let before = tops(host)
        let barBottom = host.list.adjustedContentInset.top
        let insetBefore = host.list.contentInset.top
        let first = try #require(reader(before, below: barBottom), "no row under the bars: \(before)")
        let top = try #require(before[first])
        host.banner.state = .offline
        settle()
        // The slot: 8 pt above the 36 pt capsule and 8 below it, at least.
        let room = host.list.contentInset.top - insetBefore
        #expect(room >= 52 - 0.5, "the list carries the banner's slot: \(room) pt")
        let shown = tops(host)[first]
        #expect(shown.map { abs($0 - (top + room)) <= 0.5 } == true,
                "banner shown: the first line moved from \(top) to \(shown.map { "\($0)" } ?? "off screen") pt for a \(room) pt slot")
        #expect(shown.map { $0 >= barBottom + room - 0.5 } == true, "banner shown: the first line starts under the banner")
        host.banner.state = nil
        settle()
        #expect(abs(host.list.contentInset.top - insetBefore) <= 0.25, "banner gone: the list gave its slot back")
        expectStill(host, reader: first, at: top, "banner gone")
    }

    @Test func theBannerComingAndGoingBelowTheTopLeavesTheRowsInPlace() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        host.list.contentOffset.y = 1200
        settle(0.2)
        let before = tops(host)
        let reader = try #require(reader(before, below: host.list.adjustedContentInset.top + 120), "no row on screen: \(before)")
        let top = try #require(before[reader])
        host.banner.state = .offline
        settle()
        expectStill(host, reader: reader, at: top, "banner shown")
        host.banner.state = nil
        settle()
        expectStill(host, reader: reader, at: top, "banner gone")
    }
}
#endif
