#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// T50 (Aziz, 2026-12-05): a terminal the Mac closed while the phone shows it. Its host goes at once
/// (`tabClosed`): the session stops, which ends the attach and releases a full-screen app's size
/// claim (the Mac pane gets its own grid back now, not after the reconnect grace), and no reattach
/// is tried for a terminal that is gone. What was typed and not sent is handed to the close notice
/// (`unsentText`) before the host goes, and its stored draft goes with the tab.
@MainActor @Suite(.serialized) struct TerminalClosedUnderYouTests {
    /// A Mac terminal running a full-screen app (the alternate screen: the phone holds a size claim).
    @MainActor final class FullScreenTerminal: TerminalSession {
        var programName: String { "vim" }
        var isAlternateScreen: Bool { true }
        var connectionState: TerminalConnectionState { .connecting(mac: nil) }
        var stops = 0
        var resizes: [(Int, Int)] = []
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) { resizes.append((columns, rows)) }
        func stop() { stops += 1 }
    }

    @Test func aClosedTerminalLetsGoOfItsSessionAtOnceAndHandsBackItsText() throws {
        let content = GhosttyTerminalTabContent()
        content.frameStore = nil
        let drafts = ComposerDraftStore(url: nil)
        content.drafts = drafts
        defer { content.reset() }
        var made: [FullScreenTerminal] = []
        content.sessionProvider = { _, _ in
            let session = FullScreenTerminal()
            made.append(session)
            return session
        }
        content.hasLiveSession = { _, _ in true }
        let workspace = try #require(AppStore.mock().workspaces.first { $0.tabs.contains { $0.kind == .terminal } })
        let tab = try #require(workspace.tabs.first { $0.kind == .terminal })
        _ = content.page(for: tab, in: workspace,
                         context: TerminalTabContext(safeAreaInsets: .init(), isInteractive: true,
                                                     isZoomGestureActive: false, reportScroll: { _ in }))
        let model = try #require(content.model(forTabID: tab.id))
        let session = try #require(made.last)
        #expect((model.session as AnyObject) === session)

        #expect(content.unsentText(for: tab.id) == nil, "an empty composer has nothing to hand back")
        model.composerText = "   "
        #expect(content.unsentText(for: tab.id) == nil, "whitespace is not a draft")
        model.composerText = "npm run deploy"
        #expect(content.unsentText(for: tab.id) == "npm run deploy")
        let key = ComposerDraftStore.key(macID: workspace.macID, tabID: tab.id)
        drafts.save("npm run deploy", for: key)

        content.tabClosed(tab.id)
        #expect(session.stops == 1, "the session stops at once: the attach ends and the size claim is released")
        #expect(content.model(forTabID: tab.id) == nil, "no host is left to reattach a terminal that is gone")
        #expect(drafts.text(for: key) == nil, "the closed tab's stored draft goes (the notice holds the text)")
        #expect(content.unsentText(for: tab.id) == nil)
        // Closing it again (a burst: the tab, then its workspace) does nothing more.
        content.tabClosed(tab.id)
        #expect(session.stops == 1)
    }
}
#endif
