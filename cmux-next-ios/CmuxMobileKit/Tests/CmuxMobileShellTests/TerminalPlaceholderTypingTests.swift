#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import Testing
@testable import CmuxMobileShell

/// A terminal page shown before its Mac's session exists (a cold launch: the Mac's tree is still
/// coming) is whole: its composer has its `+`, and what is typed into it reaches the Mac's
/// terminal once the live session replaces the placeholder, as keys typed while a live session
/// attaches do (Aziz, 2026-12-03: "the composer bar must always exist in its entire form").
@MainActor @Suite(.serialized) struct TerminalPlaceholderTypingTests {
    @MainActor final class Recorder: TerminalSession {
        let programName = "zsh"
        var isAlternateScreen: Bool { false }
        var connectionState: TerminalConnectionState { .connecting(mac: "Mac Studio") }
        var sent = Data()
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) { sent.append(bytes) }
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    static func show(_ content: GhosttyTerminalTabContent, _ tab: WorkspaceTab, in workspace: Workspace) {
        _ = content.page(for: tab, in: workspace,
                         context: TerminalTabContext(safeAreaInsets: .init(), isInteractive: true,
                                                     isZoomGestureActive: false, reportScroll: { _ in }))
    }

    @Test func typingIntoThePlaceholderReachesTheLiveSession() throws {
        let content = GhosttyTerminalTabContent()
        defer { content.reset() }
        content.frameStore = nil
        content.accountUserIDProvider = { "acct-placeholder" }
        content.uploaderProvider = { _, _ in { _, name, _ in "/tmp/\(name)" } }
        var workspace = try #require(AppStore.mock().workspaces.first { !$0.macID.isEmpty })
        workspace.tabs = [WorkspaceTab(id: "term-0", kind: .terminal, title: "zsh")]
        let tab = workspace.tabs[0]

        // No session yet: the placeholder page, whole, with the composer's `+`.
        Self.show(content, tab, in: workspace)
        let placeholder = try #require(content.model(forTabID: tab.id))
        #expect(placeholder.session is PendingTerminalSession)
        #expect(placeholder.uploader != nil, "the placeholder's composer can send attachments")
        placeholder.session.send(Data("ls -la\r".utf8))

        // The Mac's session comes: it replaces the placeholder and gets what was typed.
        let live = Recorder()
        content.sessionProvider = { _, _ in live }
        content.hasLiveSession = { _, _ in true }
        content.liveDataChanged()
        Self.show(content, tab, in: workspace)
        let model = try #require(content.model(forTabID: tab.id))
        #expect((model.session as AnyObject) === live)
        #expect(live.sent == Data("ls -la\r".utf8), "typed before the attach, sent to the Mac's terminal")
    }
}
#endif
