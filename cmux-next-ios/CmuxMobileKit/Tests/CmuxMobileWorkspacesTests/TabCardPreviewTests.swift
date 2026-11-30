#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
import UIKit
import WebKit
@testable import CmuxMobileWorkspaces

/// The overview's previews of panes (Leo, 2026-11-23: "we need previews of panes on our computer to
/// not be ... busted"). `ws-cmux` (mock) lists t-claude (agent), t-zsh (terminal), t-docs (browser).
@MainActor @Suite(.serialized) struct TabCardPreviewTests {
    /// A browser page left by a swipe or a tap keeps its picture on its card. The picture was
    /// taken only when the grid opened on the page itself, so a page left for another tab showed the
    /// blank globe in the grid (an off-screen web view takes no snapshot), or an older visit's page.
    @Test func aBrowserLeftForAnotherTabKeepsItsPictureOnItsCard() throws {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", sessions: AgentSessionDirectory(), clock: GridTestClock())
        let snapshots = TabCardLeaveCaptureTests.snapshots(TabCardSnapshotTests.directory())
        source.snapshots = snapshots
        source.rasterizer.snapshots = snapshots
        source.paneFilter = PaneFilterSetting(defaults: nil)
        source.paneFilter.showsBrowsers = true
        source.opened()
        let docs = try #require(source.workspace?.tabs.first { $0.id == "t-docs" })
        let macID = try #require(source.workspace?.macID)
        let key = try #require(snapshots.key(macID: macID, tabID: "t-docs"))
        let page = source.localBrowser(docs)
        // test: the page's picture is answered on cue, not by WebKit: what is checked is that leaving
        // the page asks for its picture and keeps it, not how fast a loaded host's WebKit content
        // process draws (it took past 40 s on a busy runner, run 46319844443).
        var asked: [@MainActor (UIImage?) -> Void] = []
        page.snapshotter = { _, done in asked.append(done) }
        // On screen, as the tab's page is in the app (an off-screen page takes no picture).
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        page.webView.frame = window.bounds
        window.addSubview(page.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        page.title = "docs"
        source.activate("t-docs")
        #expect(page.snapshot == nil)
        #expect(asked.isEmpty, "a page shown is not pictured")

        source.activate("t-claude")
        #expect(asked.count == 1, "leaving the page asks for its picture while it is still on screen")
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 80)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 40, width: 40, height: 40))
        }
        let encodes = snapshots.encodes
        asked.first?(picture)
        #expect(page.snapshot === picture, "the card of a page left for another tab shows that page")
        #expect(snapshots.encodes == encodes + 1, "the picture is kept as the tab's last-known one")
        #expect(!snapshots.put(picture, for: key), "the kept picture is the page's")
    }
}
#endif
