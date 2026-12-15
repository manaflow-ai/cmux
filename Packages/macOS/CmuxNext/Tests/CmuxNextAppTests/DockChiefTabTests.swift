@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// The empty Dock page's Open Chief (Austin 2026-12-15: "open Chief here... it should open up as a pane right that we
/// can close as well"): the Chief's conversation becomes the dock workspace's first tab, an ordinary conversation tab
/// (as Home's Chief pane shows it), through a same-tree daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct DockChiefTabTests {
    @Test func openChiefMakesTheChiefsConversationTheEmptyDocksFirstTab() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let daemon = services.daemon
            #expect(DockChiefTab.opens(conversation: "chief-conversation", on: daemon), "this Mac's daemon shows conversation tabs")
            #expect(!DockChiefTab.opens(conversation: nil, on: daemon), "no Chief: no Open Chief")
            let key = WorkspaceKey(rawValue: UUID().uuidString.lowercased()) // the daemon takes only lowercase UUID keys
            _ = try await connection.createWorkspaceWaitingForReply(name: "Dock", key: key)
            try await PinnedPageTests.until({ daemon.store.workspace(key: key) != nil })

            let surface = try #require(try await DockChiefTab.open(conversation: "chief-conversation", in: key, on: daemon))
            try await PinnedPageTests.until({ daemon.store.tab(surface: surface) != nil }, report: { "the Chief's tab never listed" })
            let tab = try #require(daemon.store.tab(surface: surface))
            #expect(tab.kind == .conversation)
            #expect(tab.snapshot.conversation?.conversation == "chief-conversation")
            let workspace = try #require(daemon.store.workspace(key: key))
            #expect(workspace.screens.flatMap(\.panes).flatMap(\.tabs).map(\.id) == [tab.id], "the Chief is the dock's one tab, in its own pane")
        }
    }
}
