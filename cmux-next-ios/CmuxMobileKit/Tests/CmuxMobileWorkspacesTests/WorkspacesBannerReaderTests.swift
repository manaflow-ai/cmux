#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The connection banner coming and going over the Workspaces list (gap audit A, SH-11, R2-4): below
/// the top the rows the person reads stay where they are on screen; at the top, at rest, the banner
/// is like a row arriving at the top: the list stays at its new top and the banner covers no row
/// (the rows move down by its height, and back up when it goes). The page is built as the shell
/// builds it (`Screens.swift`): the banner on the list inside its navigation stack, inline title.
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
                    .navigationBarTitleDisplayMode(.inline)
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

    /// Where the list's visible content starts, under the bars and the banner (window coordinates).
    private func contentTop(_ host: Host) -> CGFloat {
        host.list.convert(CGPoint(x: 0, y: host.list.contentOffset.y + host.list.adjustedContentInset.top), to: host.window).y
    }

    private func atTop(_ host: Host) -> Bool {
        host.list.contentOffset.y + host.list.adjustedContentInset.top <= 0.5
    }

    @Test func theBannerComingAndGoingAtTheTopKeepsTheListAtItsTopAndCoversNoRow() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        #expect(atTop(host), "the list opens at its top")
        let before = tops(host)
        let insetBefore = host.list.adjustedContentInset.top
        let firstTop = contentTop(host)
        let reader = try #require(reader(before, below: firstTop), "no row under the bars: \(before)")
        let top = try #require(before[reader])
        host.banner.state = .offline
        settle()
        // The banner showed: the list's rows are inset by its height.
        let room = host.list.adjustedContentInset.top - insetBefore
        #expect(room > 20, "the banner never took room over the list (inset \(insetBefore) -> \(host.list.adjustedContentInset.top))")
        #expect(atTop(host), "the list left its top when the banner came")
        let shown = tops(host)[reader]
        #expect(shown.map { $0 >= contentTop(host) - 0.5 } == true,
                "the banner covers the first row: its top \(shown.map { "\($0)" } ?? "off screen"), the banner's bottom \(contentTop(host))")
        #expect(shown.map { abs($0 - (top + room)) <= 0.5 } == true, "the first row did not move down by the banner's height")
        host.banner.state = nil
        settle()
        #expect(abs(host.list.adjustedContentInset.top - insetBefore) <= 0.5, "the banner's room stayed after it went")
        #expect(atTop(host), "the list left its top when the banner went")
        expectStill(host, reader: reader, at: top, "banner gone")
    }

    @Test func theBannerComingAndGoingBelowTheTopLeavesTheRowsInPlace() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        host.list.contentOffset.y = 1200
        settle(0.2)
        let before = tops(host)
        let insetBefore = host.list.adjustedContentInset.top
        let reader = try #require(reader(before, below: host.list.adjustedContentInset.top + 120), "no row on screen: \(before)")
        let top = try #require(before[reader])
        host.banner.state = .offline
        settle()
        #expect(host.list.adjustedContentInset.top - insetBefore > 20,
                "the banner never took room over the list (inset \(insetBefore) -> \(host.list.adjustedContentInset.top))")
        expectStill(host, reader: reader, at: top, "banner shown")
        host.banner.state = nil
        settle()
        #expect(abs(host.list.adjustedContentInset.top - insetBefore) <= 0.5, "the banner's room stayed after it went")
        expectStill(host, reader: reader, at: top, "banner gone")
    }
}
#endif
