import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// A Cmd-T with no loaded page to adopt draws the kept New Tab picture under its address row until its page paints.
/// The picture was kept by pane size and look only, so the page of one folder drew the picture of another folder's
/// page (the parked spare follows the focused pane's folder): that folder's chip under this page's row, then the
/// page's own (2026-12-08).
///
/// The whole path in the app, twice: the picture of a page of the same screen is drawn (the control: the key finds
/// its picture), and the picture of a page that drew another folder is not.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabColdOpenDrawsItsOwnScreenTests {
    /// The New Tab page view `pane` shows, when its tab is not `before`.
    private static func newTabPage(in pane: PaneController, after before: String?) -> AgentPaneView? {
        guard let key = pane.currentTabKey, key != before,
              let view = pane.services.agentTabs.existingView(key, machine: pane.daemon.machineID), view.model.newTab != nil else { return nil }
        return view
    }

    /// Whether the pane draws a picture under its content.
    private static func drawsPicture(_ pane: PaneContentView) -> Bool {
        guard let cover = pane.launchImageView else { return false }
        return (cover.subviews.first ?? cover).layer?.contents != nil
    }

    private static func picture(_ size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
    }

    @Test(arguments: [true, false])
    func aCmdTWithNoLoadedPageDrawsOnlyAPictureOfItsOwnScreen(sameFolder: Bool) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-own-screen-\(sameFolder ? "same" : "other")")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            window.setContentSize(CGSize(width: 1060, height: 700))
            window.layoutIfNeeded()
            let frames = AgentPaneNewTabFrame.shared
            // No page is loaded ahead of a key: the pool holds none and makes none, as right after a Cmd-T took its page.
            services.newTabSpares.holdEmpty()

            var before = pane.currentTabKey
            NewTabOpenFramesTests.useEachNewTabPage(services)
            NewTabPage.open(in: pane, seed: nil)
            try await PasswordManagerRouteTests.until({ Self.newTabPage(in: pane, after: before)?.showsToolbarRow == true },
                                                      report: { "fixture: the first Cmd-T showed no New Tab page under an address row" })
            // The chat list's first answer changes what the pictures show, once; the same list again changes nothing.
            let listed = ContinuousClock.now + .seconds(3)
            while frames.content.chats == nil, ContinuousClock.now < listed { try await Task.sleep(for: .milliseconds(50)) }

            for attempt in 1...3 {
                let shown = try #require(Self.newTabPage(in: pane, after: nil), "fixture: the pane shows no New Tab page")
                pane.view.layoutSubtreeIfNeeded()
                let area = pane.view.contentHost.bounds.size, appearance = pane.view.launchImageAppearance
                let own = try #require(shown.model.newTab)
                // The page the picture is taken of: this one as it is, or as the pool leaves a parked page when the
                // person went to a pane of another folder (that folder's context, which is the screen it then draws).
                var pictured = own
                if !sameFolder { pictured.cwd = (own.cwd ?? "") + "/another-folder" }
                shown.model.adoptNewTab(pictured)
                shown.redraw.snapshotOverride = { [weak shown] in shown.map { Self.picture($0.pictureArea.size) } }
                let generation = frames.generation, misses = frames.report["cover_screen"] ?? 0
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    shown.redraw.rememberFrame(of: shown, appearance: appearance) { done.resume() }
                }
                shown.redraw.snapshotOverride = nil
                // The list changed while the picture was taken: it showed the older list and was rightly not kept.
                if frames.generation != generation, attempt < 3 { continue }
                try #require(frames.picture(size: area, appearance: appearance) != nil,
                             "fixture: the New Tab page under its row kept no picture at the pane's size \(area)")

                // Cmd-T again: no loaded page to adopt, and the page of the tab before lends none (it counts as used).
                pane.view.clearLaunchImage()
                before = pane.currentTabKey
                NewTabOpenFramesTests.useEachNewTabPage(services)
                NewTabPage.open(in: pane, seed: nil)
                try await PasswordManagerRouteTests.until({
                    Self.drawsPicture(pane.view) || Self.newTabPage(in: pane, after: before)?.superview != nil
                }, report: { "the second Cmd-T showed neither a picture nor a page" })
                pane.view.layoutSubtreeIfNeeded()
                if frames.generation != generation, attempt < 3 { continue }
                try #require(frames.generation == generation, "fixture: the chat list changed during each of three opens; nothing was proved")
                let page = try #require(Self.newTabPage(in: pane, after: before), "the second Cmd-T showed no New Tab page")
                let context = try #require(page.model.newTab)
                try #require(context.drawsSameScreen(as: pictured) == sameFolder, """
                    fixture: the second Cmd-T's page \(sameFolder ? "draws another screen than" : "draws the same screen as") the pictured one: \
                    its folder \(context.cwd ?? "none"), the pictured page's \(pictured.cwd ?? "none")
                    """)
                try #require(pane.view.contentHost.bounds.size == area, "fixture: the pane's size changed between the two keys")
                if sameFolder {
                    #expect(Self.drawsPicture(pane.view), """
                        a Cmd-T with no loaded page drew no picture though one of its own screen is kept at its size \
                        (the page painted: \(page.model.hasPainted))
                        """)
                } else {
                    #expect(!Self.drawsPicture(pane.view), """
                        a Cmd-T with no loaded page drew the picture of a page of another folder \
                        (\(pictured.cwd ?? "none")) under the row of its own (\(context.cwd ?? "none"))
                        """)
                    #expect((frames.report["cover_screen"] ?? 0) > misses, "the ask was not counted as finding another screen's picture")
                }
                return
            }
        }
    }
}
