#if os(iOS)
import CmuxMobileDesign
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

        /// The line that stands where older turns would load, when it is drawn.
        var olderNote: UILabel? {
            scroll.subviews.lazy.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "agentChat.olderNeedsMac" && !$0.isHidden }
        }

        /// Where `row` is on screen: points below the top of the scroll view.
        func onScreen(_ row: String) -> CGFloat? {
            layout.top(of: row).map { $0 - scroll.contentOffset.y }
        }
    }

    /// The chat's newest turns `first ..< 200`, with older ones elsewhere, the reader dragged up to
    /// the oldest turn held and resting there.
    ///
    /// `offline`: the link is down the whole way up, so every ask for an older page is answered
    /// with none and older turns still on the Mac, as the chat's own source answers with no link.
    ///
    /// `category`: the person's text size, set before the chat opens (nil: the simulator's own).
    func chatAtTop(first: Int, below: CGFloat, offline: Bool = false, toast: CGFloat? = nil,
                   category: UIContentSizeCategory? = nil) async throws -> Chat {
        let source = Pages()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((first ..< 200).flatMap { Self.tall($0) }))
        if offline {
            // After the turns, as the chat's own source says it once its kept copy is in (a turn's
            // end sets the chat idle).
            store.apply(.status(.disconnected))
            source.onAsk = { [weak store] in store?.apply(.earlierPage([], hasEarlier: true)) }
        }
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { false }
        if let toast { controller.topToastHeight = { toast } }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if let category { window.traitOverrides.preferredContentSizeCategory = category }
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
        // Every turn held is in the list: one still waiting for its heights goes in above the
        // reader later, and the list asks for no older page until it has (a loaded host measured
        // the oldest turn after the drag, 2026-12-14, and the list never asked).
        for _ in 0 ..< 600 where controller.turnsWaitingAbove > 0 { await chat.frames() }
        try #require(controller.turnsWaitingAbove == 0, "\(controller.turnsWaitingAbove) turns still wait for their heights")
        // A finger drags up and lifts `below` points under the top of what is held: 0 is the very
        // top, the session line in sight; 60 has the oldest turn's prompt at the top of the screen.
        scroll.benchDecelerating = false
        scroll.benchTracking = true
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        let up = chat.fromTop - below
        for _ in 0 ..< 12 {
            scroll.contentOffset.y -= up / 12
            await chat.frames()
        }
        scroll.benchTracking = false
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        // Lifted past the top of the content (the room above the rows shrank under the finger,
        // the reader's rows held), a scroll view springs back to it. Nothing springs under a test.
        let top = -scroll.adjustedContentInset.top
        if scroll.contentOffset.y < top { scroll.contentOffset.y = top }
        await chat.frames(40)
        // With no link the line's room took the spinner's block's while the finger was down, the
        // reader's rows held: where the list's top was when the drag began is not its top now (a
        // line taller than the block leaves it higher). A person reading up to the end goes on to
        // it; this finger went a distance worked out before the drag (the fleet, 2026-12-14: left
        // 116 pt under the top, where the rows have an offset to be held by and nothing can move).
        if offline, below == 0 {
            let rest = controller.transcriptList.topRest - scroll.adjustedContentInset.top
            if scroll.contentOffset.y > rest + 0.5 {
                scroll.benchTracking = true
                scroll.delegate?.scrollViewWillBeginDragging?(scroll)
                let more = scroll.contentOffset.y - rest
                for _ in 0 ..< 6 {
                    scroll.contentOffset.y -= more / 6
                    await chat.frames()
                }
                scroll.benchTracking = false
                scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
                let now = controller.transcriptList.topRest - scroll.adjustedContentInset.top
                if scroll.contentOffset.y < now { scroll.contentOffset.y = now }
                await chat.frames(40)
            }
        }
        try #require(!controller.surface.following)
        return chat
    }

    /// The page before the oldest turn lands, and each page before that is ready when asked for:
    /// the reader stays on their rows, at every frame on the way and at rest.
    ///
    /// On the list the app runs (`ChatListEngine.steadyInThisTest`): the classic list, which unit
    /// tests otherwise run, puts rows in at estimates and lets them settle after.
    @Test(arguments: [false, true], [CGFloat(0), 60])
    func aReaderRestingAtTheTopStaysOnTheirRowsAsOlderPagesGoIn(linkReturns: Bool, below: CGFloat) async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            try await staysOnTheirRows(linkReturns: linkReturns, below: below)
        }
    }

    /// Verdict V2b (c), 2026-12-13: a chat reopened with no link and read up to the oldest turn this
    /// phone kept showed about 180 pt of nothing above that turn (the room kept for the paging
    /// spinner, which never turns with no link) and no word that older messages exist. The list now
    /// says so there, in a line as tall as the session line, with no room left empty above it. When
    /// the link is back the older pages go in above the reader, whose rows stay where they are.
    ///
    /// `toast`: how tall the screen's top toast is ("Connecting to m…", Retry). One row is 36 pt;
    /// at the larger text sizes it wraps (66) and puts Retry on a row of its own (120). The line
    /// rests under it at each, and when the height changes under a reader resting at the top.
    @Test(arguments: zip([CGFloat(0), 60, 0], [CGFloat(36), 66, 120]))
    func theEndOfWhatThisPhoneKeptSaysOlderMessagesNeedTheMac(below: CGFloat, toast: CGFloat) async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            try await staysOnTheirRows(linkReturns: true, below: below, offline: true, toast: toast)
        }
    }

    /// The person's text size changes while the reader rests at the top with no link: the toast is
    /// drawn at the new size at once, and the line is under it, whole, with the list still at its
    /// top (a pair, 2026-12-14: large to extra-extra-extra-large left the line's first line under
    /// the toast; to the largest size the list left its top). The toast's height is measured here,
    /// not said, and the size changes as it does in the app: on the window.
    @Test func theLineStaysUnderTheToastWhenTheTextSizeChangesAtTheTop() async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            let chat = try await chatAtTop(first: 179, below: 0, offline: true)
            await chat.frames(20)
            let rested = try #require(chat.olderNote, "nothing says older messages exist").frame
            let sizes: [UIContentSizeCategory] = [.extraExtraExtraLarge, .accessibilityLarge, .accessibilityExtraExtraExtraLarge, .large]
            for category in sizes {
                chat.window.traitOverrides.preferredContentSizeCategory = category
                await chat.frames(30)
                let toast = ChatEdgeSpinners.toastHeight(chat.store.connectingLine, width: chat.scroll.bounds.width, category: category)
                let note = try #require(chat.olderNote, "the line left at \(category.rawValue)")
                let line = note.frame
                #expect(line.minY >= 8 + toast + 4, "at \(category.rawValue) the line \(line) lies under a toast \(toast) pt tall")
                let whole = note.sizeThatFits(CGSize(width: line.width, height: .greatestFiniteMagnitude)).height
                #expect(line.height >= whole - 0.5, "at \(category.rawValue) the line is \(line.height) pt tall and its words take \(whole)")
                #expect(abs(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top) < 0.5,
                        "at \(category.rawValue) the reader left the top: \(chat.scroll.contentOffset.y)")
                if let first = chat.layout.items.first, let top = chat.layout.top(of: first.id) {
                    #expect(line.maxY <= top, "at \(category.rawValue) the line \(line) is over the first row at \(top)")
                }
            }
            #expect(chat.olderNote?.frame == rested, "back at the first size the line is back where it was")
        }
    }

    /// At the largest text size the line's room is taller than the paging spinner's block: the toast
    /// is three rows (120 pt on a pair) and the line wraps to many. When the link is back the block
    /// would take the line's place, and a reader resting at the top, with nothing above to be held
    /// by, went up with the difference (a pair, 2026-12-14: 43 pt at accessibility-large, 186 pt at
    /// the largest size). Their rows stay.
    @Test func aLineTallerThanTheSpinnersBlockLeavesTheReadersRowsWhenTheLinkIsBack() async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            try await staysOnTheirRows(linkReturns: true, below: 0, offline: true, toast: 120, category: .accessibilityExtraExtraExtraLarge)
        }
    }

    private func staysOnTheirRows(linkReturns: Bool, below: CGFloat, offline: Bool = false, toast toastHeight: CGFloat? = nil,
                                  category: UIContentSizeCategory? = nil) async throws {
        let chat = try await chatAtTop(first: 179, below: below, offline: offline, toast: toastHeight, category: category)
        defer { chat.window.isHidden = true }
        if offline {
            await chat.frames(20)
            let first = try #require(chat.layout.items.first?.id)
            let top = try #require(chat.layout.top(of: first))
            let state = "asks \(chat.source.asks), needs the Mac \(chat.store.olderNeedsMac), status \(chat.store.summary.status), "
                + "older \(chat.store.hasEarlierHistory), loading \(chat.store.isLoadingEarlier), on disk \(chat.store.turnsOnDisk), "
                + "room \(chat.layout.room.before), offset \(chat.scroll.contentOffset.y), spinner \(chat.controller.edgeSpinners.isShowing(.top)), "
                + "waiting \(chat.controller.turnsWaitingAbove), turns \(chat.store.turns.count), rows \(chat.layout.items.count)"
            let pill = toastHeight ?? 36
            let note = try #require(chat.olderNote, "nothing says older messages exist: \(state)")
            // The toast's room, the line (16 pt at the standard size) and the space under it; no more.
            #expect(top < pill + 84 + note.frame.height, "\(top) pt above the oldest turn held, with no link to load older ones over: \(state)")
            if category != nil {
                // The case this test is for: the line's room is taller than the spinner's block.
                try #require(chat.layout.room.before > ChatEdgeSpinners.block,
                             "the line's room \(chat.layout.room.before) is no taller than the block: the line is \(note.frame.height) pt tall")
                try #require(abs(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top) < 0.5,
                             "the reader is not at the top before the link is back: \(state)")
            }
            #expect(note.text == "Older messages load when m is reachable")
            #expect(chat.scroll.contentOffset.y >= -chat.scroll.adjustedContentInset.top - 0.5, "the list rests above its top: \(state)")
            #expect(!chat.controller.edgeSpinners.isShowing(.top), "no spinner turns with no link")
            #expect(chat.controller.edgeSpinners.noteFrame == note.frame)
            // The screen's top toast ("Connecting to m…", Retry) hangs 8 pt under the list's top
            // rest: the line rests under it, not behind it (a pair, 2026-12-14).
            let toast = CGRect(x: 0, y: 8, width: chat.scroll.bounds.width, height: pill)
            #expect(!note.frame.intersects(toast) && note.frame.minY >= toast.maxY + 4, "the line \(note.frame) lies under the top toast \(toast)")
            // The toast coming and going moves no row: its room is kept while the line shows.
            if let row = chat.readersRow, let was = chat.onScreen(row) {
                chat.store.clientError = "Couldn't reach m. Your message is still in the composer."
                await chat.frames(12)
                #expect(chat.store.pageNotice != nil)
                #expect(abs((chat.onScreen(row) ?? .infinity) - was) < 0.5, "the reader's row moved when the toast came")
                chat.store.clientError = nil
                await chat.frames(12)
                #expect(abs((chat.onScreen(row) ?? .infinity) - was) < 0.5, "the reader's row moved when the toast left")
                #expect(chat.olderNote?.frame == note.frame, "the line moved with the toast")
            }
            // The person's text size changes with the reader resting at the top: the toast is 40 pt
            // taller, and the line is still under it with the list still at its top.
            if below == 0 {
                let taller = pill + 40
                chat.controller.topToastHeight = { taller }
                chat.controller.topToastChanged()
                await chat.frames(12)
                let line = try #require(chat.olderNote).frame
                #expect(line.minY >= 8 + taller + 4, "the line \(line) lies under a toast now \(taller) pt tall")
                #expect(abs(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top) < 0.5,
                        "the reader left the top: \(chat.scroll.contentOffset.y)")
                chat.controller.topToastHeight = { pill }
                chat.controller.topToastChanged()
                await chat.frames(12)
                #expect(chat.olderNote?.frame == note.frame, "the line is back where it was")
                #expect(abs(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top) < 0.5)
            }
            #expect(note.frame.minY >= 0 && note.frame.maxY <= top, "the line \(note.frame) is over the rows (the first at \(top))")
        } else if linkReturns {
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
        // With no link nothing was on its way: the list asks again by itself once the link is back.
        if !offline { page() }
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
        #expect(abs(y - rested) < 2, "the reader's row rests \(y - rested) pt from where it was (\(chat.store.turns.count) turns held, \(chat.source.asks) asks): \(said)")
        #expect(worst < 2, "the reader's row was \(worst) pt from its place on the way: \(said)")
        #expect(!chat.controller.surface.following)
        if offline { #expect(chat.olderNote == nil, "the chat's first turn is in: nothing older is left to say") }
    }
}
#endif
