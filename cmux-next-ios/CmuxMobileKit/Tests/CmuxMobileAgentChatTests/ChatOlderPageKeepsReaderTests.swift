#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A reader resting at the top of what the chat holds, the screen not touched, stays on the rows
/// they see when older pages go in above them (Aziz's standing rule: scrolling stays intact).
///
/// Verdict V2b (d), 2026-12-13, on a phone and Mac pair: the chat was reopened with no link and
/// scrolled up to the oldest turn this phone kept (MSG 0621 at the top of the screen). When the
/// link came back the page before it was read at once and the pages after it came off the
/// phone's disk; MSG 0617 and 0618 were on screen after, with no touch. The turns there are
/// tall (a 40-word prompt and a 150-word answer), a page holds 24 of them, and the next page is
/// ready the moment it is asked for.
@MainActor
@Suite(.serialized) struct ChatOlderPageKeepsReaderTests {
    /// A source whose older pages are ready when asked for (kept ahead on disk): the ask is
    /// answered on the main queue's next turn, as the chat's own source answers from disk.
    final class Pages: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var asks = 0
        var onAsk: (@MainActor () -> Void)?
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
        func loadEarlierHistory() {
            asks += 1
            let answer = onAsk
            Task { @MainActor in answer?() }
        }
    }

    /// One tall turn, as the verifier's chat has them.
    static func tall(_ n: Int) -> [AgentSessionEvent] {
        let at = SmoothChatTests.at
        let prompt = "MSG \(n) " + (0 ..< 40).map { "m\(n)w\($0)" }.joined(separator: " ")
        let answer = "echo: MSG \(n) " + (0 ..< 150).map { "m\(n)w\($0)" }.joined(separator: " ")
        return [
            .userMessage(text: prompt, promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: at),
            .turnStarted(turnId: "t\(n)", at: at),
            .update(.agentMessageChunk(text: answer, messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: at),
        ]
    }

    @MainActor struct Chat {
        let source: Pages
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

        var fromTop: CGFloat { scroll.contentOffset.y + scroll.adjustedContentInset.top }

        /// Points between the reader and the newest row: the rows under the reader do not change
        /// in these tests, so it is the same while the reader's rows stay where they are.
        var fromBottom: CGFloat {
            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y
        }

        var layout: ChatTranscriptLayout { scroll.collectionViewLayout as! ChatTranscriptLayout }

        /// The first row of a turn under the top of what the reader sees (never the session line,
        /// which goes to the chat's first turn when a page lands).
        var readersRow: String? {
            var y = scroll.contentOffset.y + scroll.adjustedContentInset.top
            for _ in 0 ..< 4 {
                guard let row = layout.firstRow(below: y) else { return nil }
                if row.id != "session-start" { return row.id }
                y = row.top + (layout.height(of: row.id) ?? 0) + 0.5
            }
            return nil
        }

        /// The rows around `row` as the layout has them: id, top, height and the gap before each.
        func around(_ row: String) -> String {
            let items = layout.items
            guard let at = items.firstIndex(where: { $0.id == row }) else { return "gone" }
            return (max(0, at - 2) ... min(items.count - 1, at + 1)).map { index in
                let item = items[index]
                return String(format: "%@ top %.0f h %.0f gap %.0f", String(item.id.prefix(18)), Double(layout.top(of: item.id) ?? -1),
                              Double(layout.height(of: item.id) ?? -1), Double(item.gap))
            }.joined(separator: ", ")
        }

        /// Where `row` is on screen: points below the top of the scroll view.
        func onScreen(_ row: String) -> CGFloat? {
            layout.top(of: row).map { $0 - scroll.contentOffset.y }
        }
    }

    /// The chat's newest turns `first ..< 200`, with older ones elsewhere, the reader dragged up to
    /// the oldest turn held and resting there.
    func chatAtTop(first: Int) async throws -> Chat {
        let source = Pages()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((first ..< 200).flatMap { Self.tall($0) }))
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
        let chat = Chat(source: source, store: store, controller: controller, scroll: scroll, window: window)
        for _ in 0 ..< 600 where scroll.contentSize.height < 4000 || store.turns.count < 200 - first { await chat.frames() }
        try #require(scroll.contentSize.height >= 4000, "content measured \(scroll.contentSize.height)")
        try? await Task.sleep(for: .seconds(ChatFollowChase.openSeconds + 0.3))
        controller.view.layoutIfNeeded()
        // The older pages asked for on the way up wait: none is ready until the test says so.
        var settled = 0
        var last = scroll.contentSize.height
        for _ in 0 ..< 600 where settled < 20 {
            await chat.frames()
            settled = scroll.contentSize.height == last ? settled + 1 : 0
            last = scroll.contentSize.height
        }
        // A finger drags up to the oldest turn held and lifts with that turn's prompt at the top of
        // the screen, the session line just above it out of sight. (The session line is the first
        // turn's row: it leaves for the page's first turn when a page lands, which is a change the
        // reader at the very top sees, and another matter than their rows being moved. Unit tests
        // run the classic list, `ChatListEngine.isSteady`, which takes that line out a reload
        // before the page's rows go in.)
        scroll.benchDecelerating = false
        scroll.benchTracking = true
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        let up = chat.fromTop - 60
        for _ in 0 ..< 12 {
            scroll.contentOffset.y -= up / 12
            await chat.frames()
        }
        scroll.benchTracking = false
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        await chat.frames(40)
        try #require(!controller.surface.following)
        return chat
    }

    /// How far the reader's row may be from where it rested. Unit tests run the classic list
    /// (`ChatListEngine.isSteady` is false under XCTest): its rows go in at estimates and take
    /// their heights as their cells are made, so the rows just above the reader settle by a
    /// fraction of a screen after a page lands (160 pt measured here, 2026-12-13). The defect
    /// this guards is of another size: a page's own height short, 4,605 and 28,325 pt in these
    /// two cases without the fix. The steady list, which the app runs, has no unit test.
    static let near: CGFloat = 300

    /// The page before the oldest turn lands, and each page before that is ready when asked for:
    /// the reader stays on their rows, at every frame on the way and at rest.
    @Test(arguments: [false, true])
    func aReaderRestingAtTheTopStaysOnTheirRowsAsOlderPagesGoIn(linkReturns: Bool) async throws {
        let chat = try await chatAtTop(first: 179)
        defer { chat.window.isHidden = true }
        if linkReturns {
            // The link was down while the reader went up, and is back.
            chat.store.apply(.status(.disconnected))
            chat.store.apply(.historyLoading(true))
            await chat.frames(20)
        }
        let row = try #require(chat.readersRow)
        let rested = try #require(chat.onScreen(row))
        let height = chat.scroll.contentSize.height
        let before = String(format: "before: off %.0f inset %.0f room %.0f h %.0f [", Double(chat.scroll.contentOffset.y),
                            Double(chat.scroll.adjustedContentInset.top), Double(chat.layout.room.before), Double(height)) + chat.around(row) + "]"
        // Pages of 24 turns, newest first, down to the chat's first turn.
        var next = 179
        func page() {
            guard next > 0 else { return }
            let from = max(0, next - 24)
            chat.store.apply(.earlierPage((from ..< next).flatMap { Self.tall($0) }, hasEarlier: from > 0))
            next = from
        }
        chat.source.onAsk = { page() }
        if linkReturns {
            chat.store.apply(.status(.idle))
            chat.store.apply(.historyLoading(false))
        }
        page()
        var worst: CGFloat = 0
        // Each change on the way: frame, the row's place, the offset, the content's height, the room before the rows, the rows.
        var trace: [String] = []
        var was = ""
        for frame in 0 ..< 240 {
            await chat.frames()
            let y = chat.onScreen(row)
            worst = max(worst, abs((y ?? .infinity) - rested))
            let now = String(format: "y %.0f off %.0f h %.0f room %.0f rows %d", Double(y ?? -1), Double(chat.scroll.contentOffset.y),
                             Double(chat.scroll.contentSize.height), Double(chat.layout.room.before), chat.layout.items.count)
            if now != was, trace.count < 14 { trace.append("f\(frame) \(now)" + (trace.isEmpty ? " [" + chat.around(row) + "]" : "")) }
            was = now
        }
        let said = String(format: "rested y %.0f; ", Double(rested)) + before + " " + trace.joined(separator: " | ")
        try #require(chat.scroll.contentSize.height > height + 4000, "a page went in: \(height) -> \(chat.scroll.contentSize.height)")
        let y = try #require(chat.onScreen(row), "the reader's row left the list")
        #expect(abs(y - rested) < Self.near, "the reader's row rests \(y - rested) pt from where it was (\(chat.store.turns.count) turns held, \(chat.source.asks) asks): \(said)")
        #expect(worst < Self.near, "the reader's row was \(worst) pt from its place on the way: \(said)")
        #expect(!chat.controller.surface.following)
    }
}
#endif
