#if os(iOS)
@testable import CmuxMobileAgentChat
import Foundation
import Testing
import UIKit

/// Gap 6 (infinite lists, chats lane): in a running subagent's transcript, rows that arrived while
/// the reader was away from the end had no sign at all. The "↓ N new" pill counts them
/// (`SubagentUnseen`), a tap jumps to the end and follows it again, and the count clears there.
@MainActor
@Suite struct SubagentUnseenTests {
    static func message(_ id: String, _ text: String = "text") -> TurnRow { .message(id: id, markdown: text) }
    static func tools(_ first: String, _ count: Int) -> TurnRow {
        .toolGroup(id: first, calls: (0..<count).map { ACPToolCall(id: "\(first)-\($0)", title: "Read", kind: .read, status: .completed) })
    }

    @Test func onTheEndNothingCounts() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a")], following: true)
        unseen.update(rows: [Self.message("a"), Self.message("b")], following: true)
        #expect(unseen.count == 0)
        #expect(unseen.lastSeen == nil)
    }

    @Test func rowsAfterTheNewestSeenCount() {
        var unseen = SubagentUnseen()
        let seen = [Self.message("a"), Self.message("b")]
        unseen.update(rows: seen, following: true)
        // The reader leaves the end: the newest row they saw is remembered, nothing counts yet.
        unseen.update(rows: seen, following: false)
        #expect(unseen.lastSeen == "m-b")
        #expect(unseen.count == 0)
        // Mutating calls stay out of #expect: its expansion takes the value as an immutable `$0`.
        let changed = unseen.update(rows: seen + [Self.message("c")], following: false)
        #expect(changed, "a new row changes the count")
        #expect(unseen.count == 1)
        unseen.update(rows: seen + [Self.message("c"), Self.message("d"), Self.message("e")], following: false)
        #expect(unseen.count == 3)
    }

    @Test func aRowThatGrowsIsNotNew() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a", "Hel")], following: false)
        // The answer streams more text, and a run of reads takes another call: the same rows.
        let grew = unseen.update(rows: [Self.message("a", "Hello there")], following: false)
        #expect(!grew)
        unseen.update(rows: [Self.message("a"), Self.tools("c1", 1)], following: false)
        #expect(unseen.count == 1)
        unseen.update(rows: [Self.message("a"), Self.tools("c1", 4)], following: false)
        #expect(unseen.count == 1, "a call joining the run before it is not a new row")
    }

    @Test func backOnTheEndTheCountClears() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a")], following: false)
        unseen.update(rows: [Self.message("a"), Self.message("b")], following: false)
        #expect(unseen.count == 1)
        let cleared = unseen.update(rows: [Self.message("a"), Self.message("b")], following: true)
        #expect(cleared)
        #expect(unseen.count == 0)
        // Away again: counted from the newest row now.
        unseen.update(rows: [Self.message("a"), Self.message("b")], following: false)
        unseen.update(rows: [Self.message("a"), Self.message("b"), Self.message("c")], following: false)
        #expect(unseen.count == 1)
    }

    @Test func rowsLeavingTheTopMoveNothing() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a"), Self.message("b")], following: false)
        unseen.update(rows: [Self.message("a"), Self.message("b"), Self.message("c")], following: false)
        // The oldest row leaves the transcript's window: the rows after the newest seen are the same.
        unseen.update(rows: [Self.message("b"), Self.message("c")], following: false)
        #expect(unseen.count == 1)
    }

    @Test func aGoneNewestRowKeepsTheCount() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a")], following: false)
        unseen.update(rows: [Self.message("a"), Self.message("b")], following: false)
        unseen.update(rows: [Self.message("b"), Self.message("c")], following: false)
        #expect(unseen.count == 1)
    }

    static func call(_ id: String) -> ACPToolCall { ACPToolCall(id: id, title: "Edit a.swift", kind: .edit, status: .inProgress) }

    /// #72315 review (P1): the newest row was a running call (`c-X`) that ended as an edit (`e-X`);
    /// the count looked for `c-X`, never found it again, and froze. Red on base: the count stays 0.
    @Test func aNewestCallThatEndsAsAnEditKeepsCounting() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a"), .tool(Self.call("x"))], following: false)
        unseen.update(rows: [Self.message("a"), .edit(Self.call("x"))], following: false)
        #expect(unseen.count == 0, "the call that became an edit is the row the reader saw")
        unseen.update(rows: [Self.message("a"), .edit(Self.call("x")), Self.message("b")], following: false)
        #expect(unseen.count == 1, "a row after the edit counts")
        unseen.update(rows: [Self.message("a"), .edit(Self.call("x")), Self.message("b"), Self.message("c")], following: false)
        #expect(unseen.count == 2)
    }

    /// The newest row seen is gone some other way (replaced by a row with another id): the rows seen
    /// before it place it, and the count keeps moving. Red on base: frozen at 0.
    @Test func aReplacedNewestRowIsPlacedByTheRowsBeforeIt() {
        var unseen = SubagentUnseen()
        unseen.update(rows: [Self.message("a"), Self.message("b"), .question("q1")], following: false)
        unseen.update(rows: [Self.message("a"), Self.message("b"), Self.message("answer")], following: false)
        #expect(unseen.count == 0, "the row in the seen row's place is not new")
        unseen.update(rows: [Self.message("a"), Self.message("b"), Self.message("answer"), Self.message("c")], following: false)
        #expect(unseen.count == 1, "rows after it count")
        unseen.update(rows: [Self.message("b"), Self.message("answer"), Self.message("c"), Self.message("d")], following: false)
        #expect(unseen.count == 2, "re-keyed on the row now in its place, so the top leaving moves nothing")
    }

    /// #73127 review (P2): the newest rows seen were removed, not replaced (a removed answer merges
    /// the call runs around it into the run before it); a row that arrives next landed in their
    /// "place", counted 0 and took over as the newest seen, so the pill stayed one short for good.
    /// Red on base: 0, then 1 where 2 are new.
    @Test func aRowAfterRemovedNewestRowsCounts() {
        var unseen = SubagentUnseen()
        let before: [TurnRow] = [Self.message("a"), Self.tools("c1", 1), Self.message("answer"), Self.tools("c5", 1)]
        unseen.update(rows: before, following: false)
        // The answer is removed: the run after it joins the run before it (a group keeps its first
        // call's id), so the two newest rows seen are gone and nothing stands in their place.
        unseen.update(rows: [Self.message("a"), Self.tools("c1", 2)], following: false)
        #expect(unseen.count == 0, "nothing arrived")
        unseen.update(rows: [Self.message("a"), Self.tools("c1", 2), Self.message("e")], following: false)
        #expect(unseen.count == 1, "the row that arrived after the removal is new")
        unseen.update(rows: [Self.message("a"), Self.tools("c1", 2), Self.message("e"), Self.message("f")], following: false)
        #expect(unseen.count == 2)
    }
}

/// The pill on a live transcript host: counted while the reader is away, the jump puts them on the
/// end (at once with Reduce Motion, after its slide without), and the count clears there.
@MainActor
@Suite(.serialized) struct SubagentNewRowsHostTests {
    static func host(reducesMotion: Bool) async throws -> (AgentChatStore, SubagentTranscriptHost, SubagentNewRows, UIWindow) {
        let store = ListWorkCountersTests.longStore(300, running: true)
        let newRows = SubagentNewRows()
        let host = SubagentTranscriptHost(store: store, subagentID: "s", newRows: newRows)
        host.reducesMotion = { reducesMotion }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.isHidden = false
        for _ in 0..<120 where !host.positioned { await ListWorkCountersTests.frame(window) }
        try #require(host.positioned, "the transcript was placed")
        try #require(host.follows, "a running subagent opens on its end")
        return (store, host, newRows, window)
    }

    /// The reader drags three screens up from the end and lets go.
    static func leaveTheEnd(_ host: SubagentTranscriptHost, _ window: UIWindow) async {
        let view = host.list.collectionView
        host.scrollViewWillBeginDragging(view)
        let end = view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
        view.contentOffset.y = end - view.bounds.height * 3
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
    }

    /// Three new rows (an answer, a thought, a tool run), and more of the answer's text (no new row).
    static func arrive(_ store: AgentChatStore, _ window: UIWindow) async {
        store.apply(.subagentUpdate(subagentID: "s", .agentMessageChunk(text: "A new answer", messageId: "new-m1")))
        store.apply(.subagentUpdate(subagentID: "s", .agentThoughtChunk(text: "A new thought")))
        store.apply(.subagentUpdate(subagentID: "s", .toolCall(ACPToolCall(id: "new-c1", title: "Read new.swift", kind: .read, status: .completed))))
        store.apply(.subagentUpdate(subagentID: "s", .toolCall(ACPToolCall(id: "new-c2", title: "Read new2.swift", kind: .read, status: .completed))))
        for _ in 0..<10 { await ListWorkCountersTests.frame(window) }
    }

    static func bottom(_ view: UIScrollView) -> CGFloat {
        max(-view.adjustedContentInset.top, view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
    }

    @Test func rowsBelowAReaderAwayAreCountedAndTheJumpLandsAtOnceWithReduceMotion() async throws {
        let (store, host, newRows, window) = try await Self.host(reducesMotion: true)
        defer { window.isHidden = true }
        let view = host.list.collectionView
        await Self.leaveTheEnd(host, window)
        #expect(!host.follows)
        #expect(newRows.count == 0, "nothing arrived yet")
        await Self.arrive(store, window)
        #expect(newRows.count == 3, "three rows arrived below the reader (the two calls are one run)")
        let jump = try #require(newRows.jump, "the pill has a jump")
        jump()
        #expect(view.layer.animationKeys() == nil, "with Reduce Motion the jump does not slide")
        #expect(abs(view.contentOffset.y - Self.bottom(view)) <= 0.5, "the jump lands on the end")
        #expect(host.follows, "the end is followed again")
        #expect(newRows.count == 0, "the count clears on the end")
        // Followed again: a row that arrives now keeps the reader on the end, and counts nothing.
        store.apply(.subagentUpdate(subagentID: "s", .agentMessageChunk(text: "After the jump", messageId: "new-m2")))
        for _ in 0..<10 { await ListWorkCountersTests.frame(window) }
        #expect(newRows.count == 0)
        #expect(abs(view.contentOffset.y - Self.bottom(view)) <= 0.5, "following the end after the jump")
    }

    @Test func theJumpSlidesWithoutReduceMotionAndThePillStaysUntilItLands() async throws {
        let (store, host, newRows, window) = try await Self.host(reducesMotion: false)
        defer { window.isHidden = true }
        let view = host.list.collectionView
        await Self.leaveTheEnd(host, window)
        await Self.arrive(store, window)
        #expect(newRows.count == 3)
        newRows.jump?()
        #expect(view.layer.animationKeys()?.isEmpty == false, "without Reduce Motion the jump slides")
        #expect(newRows.count == 3, "the pill stays through its slide")
        var waited = 0
        while newRows.count > 0, waited < 120 {
            await ListWorkCountersTests.frame(window)
            waited += 1
        }
        #expect(newRows.count == 0, "the count clears once the slide lands")
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
        #expect(abs(view.contentOffset.y - Self.bottom(view)) <= 0.5, "the slide lands on the end")
        #expect(host.follows)
    }

    @Test func comingBackToTheEndByScrollClearsTheCount() async throws {
        let (store, host, newRows, window) = try await Self.host(reducesMotion: true)
        defer { window.isHidden = true }
        let view = host.list.collectionView
        await Self.leaveTheEnd(host, window)
        await Self.arrive(store, window)
        #expect(newRows.count == 3)
        // The reader scrolls back down to the end and lets go there.
        view.contentOffset.y = Self.bottom(view)
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
        #expect(host.follows)
        #expect(newRows.count == 0, "back on the end, the count clears")
    }
}
#endif
