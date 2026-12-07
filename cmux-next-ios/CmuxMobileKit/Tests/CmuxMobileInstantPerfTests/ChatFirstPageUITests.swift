#if os(iOS)
import CmuxMobileLive
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

// Aziz, 2026-12-06 (a screenshot of a chat on his phone): the chat opened on one short turn under
// "Showing messages since …" with the top third of the screen empty, although it had hours of
// history. A small scroll up then read a page, and the page's landing moved what he was reading.
//
// The chat's newest turn was short and the turn before it was one long streamed answer (thousands
// of `agent_message_chunk` records). The open's page (400 records) held the newest turn and the
// tail of that answer; a page starts at its first prompt, so the tail was dropped and one short
// turn was the whole first window.

@MainActor
extension InstantPerfTests {
    /// A chat whose newest turn is short and whose turn before it is one streamed answer longer
    /// than an open's page: `older` ordinary turns, the long answer (`chunks` records), the short turn.
    static func shortNewestLog(older: Int = 40, chunks: Int = 3_000) -> AgentChatLog {
        var records: [String] = []
        var prompts: [Int] = []
        var turnIDs: [String] = []
        var turnEnds: [Int] = []
        func push(_ dir: String, _ kind: String, _ msg: String) {
            let seq = records.count + 1
            records.append(#"{"sessionId":"s1","seq":\#(seq),"at":\#(1_794_000_000_000 + seq * 50),"dir":"\#(dir)","kind":"\#(kind)","msg":\#(msg)}"#)
        }
        func chunk(_ text: String) {
            push("in", "agent_message_chunk",
                 #"{"method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}}}"#)
        }
        func turn(_ prompt: String, _ body: () -> Void) {
            let id = "t\(turnIDs.count)"
            prompts.append(records.count)
            push("mux", "user_message", #"{"text":"\#(prompt)","promptId":"p\#(turnIDs.count)","turnId":"\#(id)"}"#)
            push("mux", "turn_started", #"{"turnId":"\#(id)"}"#)
            body()
            push("mux", "turn_result", #"{"status":"completed","turnId":"\#(id)"}"#)
            turnIDs.append(id)
            turnEnds.append(records.count - 1)
        }
        for index in 0..<older {
            turn("Question \(index): what does step \(index) of the reconnect do?") {
                chunk("Step \(index) reads the frame header, checks its length against the window and hands the body to the dialer. ")
                chunk("It keeps the last sequence it saw, so a second read after a reconnect starts where the first one stopped.")
            }
        }
        turn("Write the whole design down, every part of it.") {
            for index in 0..<chunks {
                // A streamed answer: a few words a record, a paragraph every 40.
                chunk(index % 40 == 39 ? "and that ends part \(index / 40).\\n\\n" : "the link keeps part \(index) in order ")
            }
        }
        turn("vgg") {
            chunk("## What changed\\n\\n1. Rows keep a stable identity.\\n2. The diff runs off the main thread.\\n\\n")
            chunk("I ran the list with 500 rows to check.")
        }
        return AgentChatLog(records: records, bytes: records.map(\.utf8.count), prompts: prompts, turnIDs: turnIDs, turnEnds: turnEnds)
    }

    /// The chat on the real transcript list (390 x 800 pt) over a phone's link to a fake Mac.
    private static func openedList(_ log: AgentChatLog) async throws
        -> (hub: AcpmuxHub, store: AgentChatStore, surface: AgentChatSurface, controller: ChatTranscriptController, window: UIWindow) {
        let fake = InstantPerfAcpmux(log)
        let hub = AcpmuxHub()
        await hub.bind(fake.channel(rtt: FlingReader.rtt, bytesPerSecond: FlingReader.bytesPerSecond))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: summary))
        let newest = try #require(log.lastTurn(before: log.count))
        let shown = await waitUntil { shows(store, newest) }
        try #require(shown, "the chat never showed \(newest)")
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(placement: .owned, surface: surface, store: store,
                                                  empty: AnyView(EmptyView()), dock: nil, jump: nil)
        controller.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: FlingReader.viewport))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (hub, store, surface, controller, window)
    }

    /// Display frames pass, each laid out, until `done` (or `seconds`).
    private static func frames(_ controller: ChatTranscriptController, seconds: Double, until done: () -> Bool = { false }) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end, !done() {
            try await Task.sleep(for: .milliseconds(16)) // test: a display frame
            controller.view.layoutIfNeeded()
        }
    }

    /// The chat opens on several screens of history, not on its one short newest turn: the reader
    /// has rows to scroll into before any page is read.
    @Test("chat_first_window_fills_screens")
    func chatFirstWindowFillsScreens() async throws {
        let log = Self.shortNewestLog()
        let opened = try await Self.openedList(log)
        defer { opened.window.isHidden = true }
        let list = opened.controller.transcriptList
        let viewport = CGFloat(FlingReader.viewport)
        // The person has not touched the screen: what the open itself brings, within 3 s.
        try await Self.frames(opened.controller, seconds: 3) { list.layout.contentHeight >= viewport * 3 }
        let height = list.layout.contentHeight
        print("CHATFIRSTPAGE window height=\(Int(height)) screens=\(String(format: "%.2f", height / viewport)) turns=\(opened.store.turns.count) earlier=\(opened.store.hasEarlierHistory)")
        #expect(height >= viewport * 3, "the first window is \(Int(height)) pt (\(String(format: "%.1f", height / viewport)) screens) of a chat with \(log.turnIDs.count) turns")
        // And the reader is still on the newest row.
        let view = list.collectionView
        let bottom = view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
        #expect(abs(view.contentOffset.y - max(bottom, -view.adjustedContentInset.top)) <= 1, "the open left the newest row: offset \(view.contentOffset.y), bottom \(bottom)")
        await opened.hub.bind(nil)
    }

    /// The reader scrolls up slowly across every page boundary of the chat: no row they see moves
    /// by anything but their own scroll, whatever lands above.
    @Test("chat_older_page_holds_reader")
    func chatOlderPageHoldsReader() async throws {
        let log = Self.shortNewestLog()
        let opened = try await Self.openedList(log)
        defer { opened.window.isHidden = true }
        let list = opened.controller.transcriptList
        let view = list.collectionView
        try await Self.frames(opened.controller, seconds: 1)
        opened.surface.following = false
        /// Where each row on screen is, on screen.
        func onScreen() -> [String: CGFloat] {
            var out: [String: CGFloat] = [:]
            let seen = view.contentOffset.y...(view.contentOffset.y + view.bounds.height)
            for item in list.layout.items where item.id != "session-start" {
                guard let top = list.layout.top(of: item.id), let height = list.layout.height(of: item.id),
                      top <= seen.upperBound, top + height >= seen.lowerBound else { continue }
                out[item.id] = top - view.contentOffset.y
            }
            return out
        }
        var worst: CGFloat = 0
        var worstAt = ""
        var pages = 0
        var turns = opened.store.turns.count
        // Six seconds of a slow drag up: 4 pt a frame, as a thumb reading does.
        for frame in 0..<360 {
            let before = onScreen()
            let from = view.contentOffset.y
            view.contentOffset.y = max(from - 4, -view.adjustedContentInset.top)
            let asked = view.contentOffset.y - from
            // What lands between frames (a page from the Mac, rows laid out) lands here.
            try await Task.sleep(for: .milliseconds(16)) // test: a display frame
            opened.controller.view.layoutIfNeeded()
            if opened.store.turns.count != turns {
                turns = opened.store.turns.count
                pages += 1
            }
            let after = onScreen()
            for (id, was) in before {
                guard let now = after[id] else { continue }
                let moved = abs((now - was) + asked)
                if moved > worst {
                    worst = moved
                    worstAt = "frame \(frame) row \(id): \(was) -> \(now), scrolled \(asked)"
                }
            }
        }
        print("CHATFIRSTPAGE shift worst=\(String(format: "%.1f", worst)) pages=\(pages) turns=\(turns) at=\(worstAt)")
        #expect(pages > 0, "no older page landed while the reader scrolled up")
        #expect(worst <= 1, "a row the reader saw moved \(worst) pt as a page landed (\(worstAt))")
        await opened.hub.bind(nil)
    }
}
#endif
