#if os(iOS)
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Jump to bottom while the reader is up in history: the list becomes the chat's newest turns, held in memory
/// below the reader's window (`AgentChatStore.newestTurns`). Their rows were built and measured in the jump's
/// own frame, 25 rows and 9 to 14 ms of measuring (the chat bench's jumpToBottom, the worst frame of its idle
/// and stream passes). While the list rests they are now built, laid out and measured ahead
/// (`ChatTranscriptList.warmNewest`), and the jump only puts them in.
@MainActor
@Suite(.serialized) struct ChatJumpToBottomWarmTests {
    final class Paging: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var readsFirstPage: Bool { true }
        func loadFirstPage() {}
        func loadAfterFirstPage() {}
        func leaveFirstPage() {}
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
        func loadEarlierHistory() {}
    }

    @MainActor struct Chat {
        let store: AgentChatStore
        let controller: ChatTranscriptController
        let scroll: ChatTranscriptCollectionView
        let window: UIWindow

        func frames(_ count: Int = 1) async {
            for _ in 0 ..< count {
                try? await Task.sleep(for: .milliseconds(16))
                controller.view.layoutIfNeeded()
            }
        }

        func until(_ done: () -> Bool) async {
            for _ in 0 ..< 400 where !done() { await frames() }
        }

        var list: ChatTranscriptList { controller.transcriptList }
    }

    /// Turns 30 to 119, the reader on t30 (the top of what they read, off this phone's disk) and t100 to t119 held
    /// in memory as the chat's newest turns.
    private func readerUpInHistory() async throws -> Chat {
        let store = AgentChatStore(source: Paging())
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((60..<120).flatMap { SmoothChatTests.turn($0) }))
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        let chat = Chat(store: store, controller: controller, scroll: scroll, window: window)
        await chat.until { scroll.contentSize.height >= 4000 }
        try? await Task.sleep(for: .seconds(ChatFollowChase.openSeconds + 0.3))
        let directory = FileManager.default.temporaryDirectory.appending(path: "jumpwarm-\(UUID().uuidString)")
        store.makeSpill = { RowSpill(directory: directory, pageSize: 20, maxRows: 100_000) }
        store.makeNewerSpill = { RowSpill(directory: directory.appending(path: "newer"), pageSize: 20, maxRows: 100_000) }
        store.apply(.earlierPage((30..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await chat.frames(20)
        try #require(store.spillOlder(keeping: 20) > 0)
        await chat.frames(20)
        controller.scrollTranscript(toTop: true, animated: false)
        await chat.until { store.shownTurns.first?.id == "t30" && !store.isLoadingNewer && store.hasNewerHistory }
        try #require(store.shownTurns.first?.id == "t30", "the jump to top landed on \(store.shownTurns.first?.id ?? "-")")
        try #require(!store.newestTurns.isEmpty, "the chat's newest turns are held in memory below the window")
        return chat
    }

    private func onTheSteadyList(_ body: () async throws -> Void) async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            try await ChatListMemoryPressure.$ignoredInThisTest.withValue(true) { try await body() }
        }
    }

    /// A second of rest up in history: every row of the newest turns has its height, and the jump to the newest
    /// row measures none of them in its frame.
    @Test func aJumpToBottomAfterARestMeasuresNothingInItsFrame() async throws {
        try await onTheSteadyList {
            let chat = try await readerUpInHistory()
            defer { chat.window.isHidden = true }
            await chat.frames(60)
            await chat.until { chat.list.warmRows > 0 && chat.list.warmWaiting == 0 }
            #expect(chat.list.warmRows > 20, "the newest turns' rows are kept warm: \(chat.list.warmRows)")
            #expect(chat.list.warmWaiting == 0, "\(chat.list.warmWaiting) warm rows still wait for a height")

            let measuredBefore = chat.list.measuredNowRows
            chat.list.showNewest()
            let measured = chat.list.measuredNowRows - measuredBefore
            #expect(!chat.store.hasNewerHistory, "the list is the chat's newest turns")
            #expect(measured == 0, "the jump measured \(measured) rows in its frame")
            #expect(chat.list.warmRows == 0, "the rows are the list's own once it shows them")
            await chat.frames(10)
            #expect(chat.store.shownTurns.last?.id == "t119")
        }
    }

    /// Without the rest the jump still lands: the rows not warm yet are measured as they go in, as before.
    @Test func aJumpToBottomAtOnceStillLands() async throws {
        try await onTheSteadyList {
            let chat = try await readerUpInHistory()
            defer { chat.window.isHidden = true }
            chat.list.showNewest()
            #expect(!chat.store.hasNewerHistory)
            #expect(chat.list.warmRows == 0)
            await chat.frames(10)
            #expect(chat.store.shownTurns.last?.id == "t119")
        }
    }

    /// A long message's pieces get their text ahead of a fling: the band reaches farther on the side the text
    /// comes in from, and never less than its margin either way.
    @Test func theFillBandReachesAheadOfTheMotion() {
        let shown = CGRect(x: 0, y: 1000, width: 360, height: 800)
        let rest = NativeMarkdownView.band(shown: shown, moved: 0)
        let up = NativeMarkdownView.band(shown: shown, moved: -120)
        let down = NativeMarkdownView.band(shown: shown, moved: 120)
        #expect(rest.minY < shown.minY && rest.maxY > shown.maxY)
        #expect(shown.minY - rest.minY == rest.maxY - shown.maxY, "at rest the same either way")
        // Moving up its window (a fling toward newer rows): the text below comes in.
        #expect(up.maxY - shown.maxY >= 120 * 10, "ahead of the motion: \(up.maxY - shown.maxY)")
        #expect(shown.minY - up.minY == shown.minY - rest.minY, "behind it, the margin")
        #expect(shown.minY - down.minY >= 120 * 10)
        #expect(down.maxY - shown.maxY == rest.maxY - shown.maxY)
    }
}
#endif
