#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// Aziz, 2026-12-03: "why can't I connect to a terminal from my build rn". A terminal opened from
/// New Tab is this phone's tab first (`pending-…`), then the Mac's (`s35`). The tab list shows the
/// Mac's tab, and prepares its card on the Mac's session, as soon as the local tab stops waiting:
/// before the local tab's page takes the Mac's id. The takeover then left that page on its
/// "Connecting to <Mac>…" placeholder under an id marked live. Nothing attached (the Mac's log has
/// no attach-surface for s35 or s36 until the app restarted) and Retry had nothing to retry.
@MainActor @Suite(.serialized) struct TerminalNewTabTakeoverTests {
    /// A Mac terminal's session: started by a page, stopped when let go.
    @MainActor final class MacTerminal: TerminalSession {
        var programName: String { "zsh" }
        var isAlternateScreen: Bool { false }
        var connectionState: TerminalConnectionState { .connecting(mac: nil) }
        var stops = 0
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() { stops += 1 }
    }

    /// What the Mac's tree lists, and every session the content asked it for.
    @MainActor final class Mac {
        var lists = true
        var made: [MacTerminal] = []
    }

    struct Rig {
        let content: GhosttyTerminalTabContent
        let mac: Mac
        /// The workspace while the local tab waits, and once the Mac's tab took it over.
        let waiting: Workspace
        let listed: Workspace
        let local: WorkspaceTab
        let macTab: WorkspaceTab
    }

    static func rig() throws -> Rig {
        let content = GhosttyTerminalTabContent()
        content.frameStore = nil
        content.drafts = nil
        content.accountUserIDProvider = { "acct-takeover" }
        let mac = Mac()
        content.sessionProvider = { _, _ in
            guard mac.lists else { return nil }
            let session = MacTerminal()
            mac.made.append(session)
            return session
        }
        content.hasLiveSession = { _, _ in mac.lists }
        var waiting = try #require(AppStore.mock().workspaces.first { !$0.macID.isEmpty })
        let local = WorkspaceTab(id: WorkspaceTab.provisionalIDPrefix + "a1b2c3d4", kind: .terminal, title: "Terminal")
        let macTab = WorkspaceTab(id: "s35", kind: .terminal, title: "zsh")
        waiting.tabs = [local]
        var listed = waiting
        listed.tabs = [macTab]
        return Rig(content: content, mac: mac, waiting: waiting, listed: listed, local: local, macTab: macTab)
    }

    static func show(_ content: GhosttyTerminalTabContent, _ tab: WorkspaceTab, in workspace: Workspace) {
        _ = content.page(for: tab, in: workspace,
                         context: TerminalTabContext(safeAreaInsets: .init(), isInteractive: true,
                                                     isZoomGestureActive: false, reportScroll: { _ in }))
    }

    @Test func aTabWhoseCardWasPreparedBeforeTheTakeoverAttachesItsPage() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        // New Tab > New Terminal: the local tab's page, waiting for the Mac.
        Self.show(rig.content, rig.local, in: rig.waiting)
        #expect(rig.content.shownModel(forTabID: rig.local.id)?.session is PendingTerminalSession)
        #expect(rig.mac.made.isEmpty, "a local tab asked the Mac for a session")

        // The Mac answered: the list shows its tab, and the tab's card is prepared on its session.
        rig.content.prepareCard(for: rig.macTab, in: rig.listed)
        #expect(rig.mac.made.count == 1)

        // The local tab takes the Mac's id: its page (the one on screen) gets the Mac's session.
        rig.content.rebind(from: rig.local.id, to: rig.macTab, in: rig.listed)
        let shown = try #require(rig.content.shownModel(forTabID: rig.macTab.id))
        #expect(!(shown.session is PendingTerminalSession), "the page stayed on its Connecting… placeholder")
        #expect((shown.session as AnyObject) === rig.mac.made.last, "the page shows a session the Mac did not make")
        #expect(rig.content.model(forTabID: rig.macTab.id) === shown, "the tab's host is not the page's")
        // The card's session, which no page started, is let go.
        #expect(rig.mac.made.first?.stops == 1)
        #expect(rig.content.shownModel(forTabID: rig.local.id) == nil)
    }

    @Test func aTabTheMacHasNotListedYetAttachesOnceItIs() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Self.show(rig.content, rig.local, in: rig.waiting)

        // The Mac's answer came before its tree listed the tab.
        rig.mac.lists = false
        rig.content.rebind(from: rig.local.id, to: rig.macTab, in: rig.listed)
        #expect(rig.content.shownModel(forTabID: rig.macTab.id)?.session is PendingTerminalSession)

        // The tree lists it now: the page already shown gets the Mac's session.
        rig.mac.lists = true
        rig.content.liveDataChanged()
        let shown = try #require(rig.content.shownModel(forTabID: rig.macTab.id))
        #expect(!(shown.session is PendingTerminalSession), "the page was never offered the Mac's session")
        #expect((shown.session as AnyObject) === rig.mac.made.last)
        #expect(rig.mac.made.count == 1)
    }

    @Test func aPlainTakeoverStillAttachesOnce() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Self.show(rig.content, rig.local, in: rig.waiting)
        rig.content.rebind(from: rig.local.id, to: rig.macTab, in: rig.listed)
        let shown = try #require(rig.content.shownModel(forTabID: rig.macTab.id))
        #expect((shown.session as AnyObject) === rig.mac.made.last)
        #expect(rig.mac.made.count == 1, "the takeover asked the Mac for \(rig.mac.made.count) sessions")
        #expect(rig.mac.made.first?.stops == 0)
    }
}
#endif
