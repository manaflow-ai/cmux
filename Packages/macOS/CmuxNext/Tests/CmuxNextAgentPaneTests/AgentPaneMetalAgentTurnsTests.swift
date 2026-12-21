import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// Turns another agent's message started, at the acpmux record boundary, as the React pane draws them (verify
/// ea00197c, agentmsg-3, -4, -5, -open): acpmux's inbox notice is "Received N messages" or the one message's line,
/// never the notice's text as a bubble; a failed card offers Retry or Continue only where React's does; an opened
/// message is its Markdown in a card with a corner Copy, and copies as React's Markdown.
@Suite("Metal transcript agent-message turns")
struct AgentPaneMetalAgentTurnsTests {
    static let note = AgentPaneMetalReceivedTests.note
    static let refused: [String: Any] = ["status": "failed", "durationMs": 100.0,
                                         "errorText": "Request failed with status 403 Forbidden"]

    /// acpmux's inbox notice for one thread from `cli` (hub/inbox.rs `render`, the notice holding its messages whole).
    static func inbox(_ messages: [String]) -> [String: Any] {
        let held = messages.enumerated().map { n, text -> [String: Any] in
            ["promptId": "p\(n)", "from": "cli", "at": Double(n), "text": text]
        }
        let thread: [String: Any] = ["threadId": "from:cli", "label": "messages", "new": messages.count, "from": ["cli"],
                                     "promptIds": held.map { $0["promptId"] ?? "" }, "blocker": true,
                                     "preview": messages.last ?? "", "messages": held]
        return ["text": "[inbox] New messages from other agents in 1 thread.\n\n- [blocker] \(messages.count) new in cli",
                "_meta": ["provenance": ["kind": "inbox_notice", "noticeId": "n", "threads": [thread]] as [String: Any]]]
    }

    static func agentMessage(_ text: String, msgID: String? = nil) -> [String: Any] {
        var provenance: [String: Any] = ["kind": "agent_message", "from": "cli"]
        if let msgID { provenance["msgId"] = msgID }
        return ["text": text, "_meta": ["provenance": provenance]]
    }

    /// One turn per prompt (`msg`, a person's when it carries only text), each failing with a refused credential,
    /// in a Claude Code chat with a login; the prompt's record is seq 3n+1, its result 3n+3.
    static func turns(_ prompts: [[String: Any]], result: [String: Any] = refused) -> AgentPaneMetalRecords {
        var records = AgentPaneMetalRecords(harness: "claude")
        records.logins = ["claude"]
        for (n, msg) in prompts.enumerated() {
            let at = Double(n * 1000)
            for record: [String: Any] in [
                ["seq": 3 * n + 1, "dir": "mux", "kind": "user_message", "at": at, "msg": msg],
                ["seq": 3 * n + 2, "dir": "mux", "kind": "turn_started", "at": at + 1],
                ["seq": 3 * n + 3, "dir": "mux", "kind": "turn_result", "at": at + 100, "msg": result],
            ] { _ = records.take(record) }
        }
        return records
    }

    /// A failed turn's card buttons (labels) and its footer's buttons (actions), by the result's seq.
    static func failure(_ records: AgentPaneMetalRecords, _ seq: Int) throws -> (card: [String], footer: [String]) {
        let card = try #require(records.items.first { $0.id == "failure-\(seq)" })
        let spec = MacAgentPaneMarks.plainTitle(card.title).split(separator: Character(MacAgentPaneMarks.field),
                                                                   omittingEmptySubsequences: false)[2]
        let footer = try #require(records.items.first { $0.id == "footer-\(seq)" })
        let fields = MacAgentPaneMarks.plainTitle(footer.title).dropFirst()
            .split(separator: Character(MacAgentPaneMarks.field)).dropFirst()
        return (spec.split(separator: "\t").map { String($0.split(separator: "=")[1]) },
                fields.map { String($0.split(separator: "=")[0].split(separator: ":")[0]) })
    }

    // MARK: The failed card (agentmsg-4, -5)

    /// React keeps the older cards (nothing went on past them) with no Retry and a Fork-only footer; the last turn,
    /// another agent's message, offers Retry with its model menu.
    @Test func onlyTheLastTurnOffersRetry() throws {
        let records = Self.turns([Self.inbox(["one", "two"]), Self.inbox(["## Planning the layout"]),
                                  Self.agentMessage("Planning")])
        let older = ["Sign in again", "Use an API key", "Switch model"]
        #expect(try Self.failure(records, 3).card == older)
        #expect(try Self.failure(records, 3).footer == ["fork"])
        #expect(try Self.failure(records, 6).card == older)
        #expect(try Self.failure(records, 6).footer == ["fork"])
        #expect(try Self.failure(records, 9).card == ["Sign in again", "Use an API key", "Retry", "Switch model"])
        #expect(try Self.failure(records, 9).footer == ["retry", "retry-model", "fork"])
    }

    /// An inbox notice has no prompt to send again: its turn's lead is Continue, and its footer's Retry is acpmux's,
    /// with no model menu (agentmsg-3).
    @Test func anInboxTurnContinues() throws {
        let records = Self.turns([Self.inbox(["one", "two"])])
        let drawn = try Self.failure(records, 3)
        #expect(drawn.card == ["Sign in again", "Use an API key", "Continue", "Switch model"])
        #expect(drawn.footer == ["retry-footer", "fork"])
    }

    /// The person's last prompt stays the retry target under later agents' turns: its footer keeps Retry and the model
    /// menu, and a failure that is not a sign-in keeps Retry on its card too. A person's later prompt takes it.
    @Test func thePersonsLastPromptKeepsItsRetry() throws {
        let unreachable: [String: Any] = ["status": "failed", "durationMs": 100.0, "errorCode": "unreachable"]
        let records = Self.turns([["text": "Hello"], Self.inbox(["one"])], result: unreachable)
        #expect(try Self.failure(records, 3).card == ["Retry", "Switch model"])
        #expect(try Self.failure(records, 3).footer == ["retry", "retry-model", "fork"])
        let later = Self.turns([["text": "Hello"], ["text": "Again"]], result: unreachable)
        #expect(try Self.failure(later, 3).card == ["Switch model"])
        #expect(try Self.failure(later, 3).footer == ["fork"])
    }

    // MARK: The inbox notice (agentmsg-3, -4)

    /// Two messages are one "Received 2 messages" row in the open "Failed after" fold, opening to their lines; the
    /// notice's own text is never a bubble.
    @Test func twoMessagesAreOneReceivedRow() throws {
        var records = Self.turns([Self.inbox(["## Planning the layout\n- the shelf packer", "Which step failed first?"])])
        #expect(!records.items.contains { $0.role == .user })
        let fold = try #require(records.items.first)
        #expect(MacAgentPaneMarks.isOpenTitle(fold.title) && fold.title.hasPrefix(MacAgentPaneMarks.unprompted + "Failed after 0s"))
        let group = try #require(records.items.dropFirst().first)
        #expect(group.id == "u1" && AgentPaneMetalReceived.isReceived(group))
        #expect(try #require(AgentPaneMetalReceivedTests.laid(group)).text == "Received 2 messages")
        let lines = ["u1-m0", "u1-m1"]
        #expect(records.items.filter { lines.contains($0.id) }.allSatisfy { $0.title == MacAgentPaneMarks.hidden })
        _ = records.toggle("u1")
        let shown = records.items.filter { lines.contains($0.id) }
        #expect(shown.count == 2 && shown.allSatisfy(AgentPaneMetalReceived.isReceived))
        #expect(try #require(AgentPaneMetalReceivedTests.laid(shown[0])).text == "cli Planning the layout")
        // Their words stay shut until a line opens.
        #expect(records.items.first { $0.id == "u1-m0-body" }?.title == MacAgentPaneMarks.hidden)
    }

    /// One message is that message's own line.
    @Test func oneMessageIsItsLine() throws {
        let records = Self.turns([Self.inbox(["## Planning the layout\n- the shelf packer"])])
        let line = try #require(records.items.dropFirst().first)
        #expect(try #require(AgentPaneMetalReceivedTests.laid(line)).text == "cli Planning the layout")
    }

    /// A notice naming no thread is acpmux's bookkeeping: no row, no bubble.
    @Test func aNoticeWithNoThreadDrawsNothing() {
        let msg: [String: Any] = ["text": "[inbox] New messages", "_meta": ["provenance": ["kind": "inbox_notice"]]]
        let records = Self.turns([msg])
        #expect(!records.items.contains { $0.role == .user || AgentPaneMetalReceived.isReceived($0) })
    }

    /// A turn a message started has no bubble: its fold keeps a turn's room under the turn before (React 57 from the
    /// footer's buttons to the fold's line, against Metal's 28), and its rule shows while it is open over its work. Its
    /// error card sits 5 lower under a row of its work than under its fold, as what shows over it changes.
    @Test func aMessageTurnKeepsATurnsRoom() throws {
        var records = Self.turns([["text": "Hello"], Self.inbox(["## Planning the layout\n- the shelf packer"])])
        let person = try #require(records.items.firstIndex { $0.id == "fold-3" })
        let message = try #require(records.items.firstIndex { $0.id == "fold-6" })
        #expect(!records.items[person].title.hasPrefix(MacAgentPaneMarks.unprompted))
        #expect(records.items[message].title.hasPrefix(MacAgentPaneMarks.unprompted))
        func laid(_ items: [TranscriptItem], _ index: Int) throws -> LaidBlock {
            let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
            document.setItems(items)
            return document.laidBlock(try #require(document.blocks.firstIndex { Int($0.item) == index })).block
        }
        var bare = records.items
        bare[message].title.removeFirst()
        #expect(try laid(records.items, message).height - laid(bare, message).height == 29)
        #expect(try !laid(records.items, message).rects.isEmpty)
        func room(_ seq: Int) -> String? {
            records.items.first { $0.id == "failure-\(seq)" }.map { MacAgentPaneMarks.plainTitle($0.title)
                .split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false).dropFirst(4).first
                .map(String.init) ?? "" }
        }
        #expect(room(3) == "" && room(6) == "row")
        let ops = records.toggle("fold-6")
        #expect(room(6) == "")
        #expect(ops.contains { if case let .replace(_, item) = $0 { item.id == "failure-6" } else { false } })
        #expect(try laid(records.items, message).rects.isEmpty)
        _ = records.toggle("fold-6")
        _ = records.toggle("u4")
        #expect(room(6) == "row")
    }

    // MARK: The opened message (agentmsg-open)

    /// Opened, the message is its Markdown in a card 16 in from the row, with its corner Copy, then Details (the prompt
    /// as the agent got it); "---" under a line stays in its paragraph, as React draws it, and a selection of the
    /// card copies React's Markdown: blank lines around the heading and the list.
    @Test func anOpenedMessageIsMarkdownInACard() throws {
        let text = "[cmux agent message] from cli\nMessage id: msg_v1\n\(Self.note)\n---\n## Planning the layout\n"
            + "- thought text r1\n--- end of message msg_v1 ---"
        var records = Self.turns([Self.agentMessage(text, msgID: "other")])
        _ = records.toggle("u1")
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems(records.items)
        let body = try #require(document.items.firstIndex { $0.id == "u1-body" })
        let blocks = document.blocks.indices.filter { Int(document.blocks[$0].item) == body }
        #expect(blocks.map { document.blocks[$0].kind } == [.paragraph, .heading, .listItem, .paragraph])
        let first = document.laidBlock(try #require(blocks.first)).block
        #expect(first.controls.contains { $0.action == "copy-message" })
        // The card's ring starts 16 in from the row's left edge (30 at this width).
        #expect(first.rects.first.map { abs($0.rect.minX - 46) < 0.01 } == true)
        let last = try #require(blocks.last)
        let selection = TranscriptSelection(anchor: TranscriptPosition(block: try #require(blocks.first), index: 0),
                                            focus: TranscriptPosition(block: last, index: (document.displayText(last) as NSString).length))
        #expect(selection.clipboard(in: document).plain == "[cmux agent message] from cli\nMessage id: msg_v1\n\(Self.note)\n---"
            + "\n\n## Planning the layout\n\n- thought text r1\n\n--- end of message msg_v1 ---")
        // No Details when the words are the prompt as sent; with a msgId acpmux's envelope goes behind Details.
        #expect(!records.items.contains { $0.id == "u1-details" })
        var wrapped = Self.turns([Self.agentMessage(text, msgID: "msg_v1")])
        #expect(wrapped.items.contains { $0.id == "u1-details" })
        // Opened, Details is the prompt as the agent got it in its own card, its top edge on the first line (verify
        // cb5ef7b env-details: Metal ran the lines on from the Details line with no top edge); the error card under it
        // keeps its fold's room.
        _ = wrapped.toggle("u1")
        // Opened (a closed line's rows are stubs), the body is the message without acpmux's envelope.
        #expect(wrapped.items.contains { $0.id == "u1-body" && $0.text == Array("## Planning the layout\n- thought text r1".utf8) })
        _ = wrapped.toggle("u1-details")
        document.setItems(wrapped.items)
        let details = try #require(document.items.firstIndex { $0.id == "u1-details" })
        // One card: the top edge on the first line only (verify 53d0b62 details: every line drew its own top edge).
        let lines = document.blocks.indices.filter { Int(document.blocks[$0].item) == details && document.blocks[$0].kind == .toolLine }
        #expect(lines.count > 2)
        let tops = lines.map { document.laidBlock($0).block.rects.first.map { $0.corners & 3 == 3 } ?? false }
        #expect(tops == [true] + Array(repeating: false, count: lines.count - 1))
        let card = try #require(wrapped.items.first { $0.id == "failure-3" })
        #expect(MacAgentPaneMarks.plainTitle(card.title).split(separator: Character(MacAgentPaneMarks.field),
                                                                omittingEmptySubsequences: false).dropFirst(4).first ?? "" == "")
    }

    // MARK: verify 558bb23 (7c, fold anchor)

    /// The view as the Mac host builds it: the records' items in a document, a 300 pt viewport following the bottom.
    static func view(_ items: [TranscriptItem]) -> TranscriptViewport {
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems(items)
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(300)
        viewport.scrollToBottom()
        _ = viewport.frame()
        return viewport
    }

    /// Applies a toggle's ops as the Mac host does (`MetalTranscriptNSView.replaceItem`: the document, then the view).
    static func apply(_ ops: [AgentPaneMetalRecords.Op], to viewport: TranscriptViewport) {
        for op in ops {
            switch op {
            case .replace(let index, let item): viewport.document.replaceItem(at: index, with: item)
            case .append(let item): viewport.document.append([item])
            default: break
            }
            viewport.contentChanged()
        }
    }

    /// Opening a fold keeps the row the reader pressed where it was on screen, as React does; what it opens grows down
    /// and the view stops following the bottom (verify 558bb23 7-am-1..3: the row moved up 64 and 130 pt).
    @Test func openingAFoldKeepsItsRow() throws {
        let prompts: [[String: Any]] = [["text": "Hello"], Self.inbox(["## Planning the layout\n- the shelf packer", "Which step failed first?"])]
        func screen(_ viewport: TranscriptViewport, _ id: String) throws -> Double {
            let item = try #require(viewport.document.items.firstIndex { $0.id == id })
            return viewport.document.top(of: viewport.document.firstBlock(ofItem: item)) - viewport.offset
        }
        for id in ["u4", "u4-m0"] {
            var records = Self.turns(prompts)
            if id != "u4" { _ = records.toggle("u4") }
            let kept = Self.view(records.items), moved = Self.view(records.items)
            let before = try screen(kept, id)
            let ops = records.toggle(id)
            kept.keeping(itemID: id) { Self.apply(ops, to: kept) }
            Self.apply(ops, to: moved)
            _ = kept.frame()
            _ = moved.frame()
            let after = try screen(kept, id), pinned = try screen(moved, id)
            #expect(abs(after - before) < 0.5, "\(id)")
            #expect(!kept.followsBottom)
            // Pinned to the bottom, the row would have gone up by what opened under it.
            #expect(pinned < before - 30, "\(id)")
        }
    }

    /// An opened message's card is drawn a slice per block: every slice starts on a whole device pixel and meets the
    /// next on one at any offset, so no seam shows under its heading and Details' top edge is one crisp row (verify
    /// 558bb23 7c: a rule under each heading; a soft two-row top edge).
    @Test func anOpenedMessagesCardMeetsOnWholePixels() throws {
        var records = Self.turns([Self.agentMessage("## Second note\n- one **bold** point and `code`")])
        _ = records.toggle("u1")
        let viewport = Self.view(records.items)
        viewport.scale = 2
        let body = try #require(viewport.document.items.firstIndex { $0.id == "u1-body" })
        viewport.setOffset(viewport.document.top(of: viewport.document.firstBlock(ofItem: body)) - 40.3, byReader: true)
        let card = viewport.frame().blocks.filter { Int(viewport.document.blocks[$0.index].item) == body }
        #expect(card.count == 2)
        for block in card {
            let pixels: Double = block.y * 2
            #expect(pixels.rounded() == pixels)
        }
        for (upper, lower) in zip(card, card.dropFirst()) {
            let end: Double = upper.y + Double(upper.block.height)
            #expect(end == lower.y)
        }
    }

    /// Pointed at, the line shows the message's age at its end (ReceivedActions' MessageTime: "18 minutes ago"), never
    /// copied; Details takes the text's ink while pointed at (`.cv-received__more:hover`), as React's (verify 558bb23
    /// 7c: no age; "Details" stayed grey).
    @Test func aPointedLineShowsItsAgeAndDetailsLights() throws {
        let now: Double = Date().timeIntervalSince1970 * 1000
        let sent: Double = now - 18 * 60_000 - 5000
        let msg = Self.agentMessage(AgentPaneMetalReceivedTests.envelope("## Second note", id: "msg_v1"), msgID: "msg_v1")
        var records = AgentPaneMetalRecords(harness: "claude")
        let record: [String: Any] = ["seq": 1, "dir": "mux", "kind": "user_message", "at": sent, "msg": msg]
        _ = records.take(record)
        _ = records.toggle("u1")
        func laid(_ id: String) throws -> LaidBlock {
            let item = try #require(records.items.first { $0.id == id })
            return try #require(AgentPaneMetalReceivedTests.laid(item))
        }
        let line = try laid("u1")
        #expect(line.text == "cli Second note")
        let age = line.glyphs.filter(\.revealsOnHover)
        #expect(!age.isEmpty && line.glyphs.contains { !$0.revealsOnHover })
        #expect(age.allSatisfy { $0.isDrawn(item: 0, hovered: 0) && !$0.isDrawn(item: 0, hovered: nil) })
        // Its end 16 in from the column's (the opened card's right edge).
        let right: CGFloat = try #require(laid("u1-body").rects.first).rect.maxX
        let end: CGFloat = try #require(age.map { CGFloat($0.x) }.max())
        #expect(end < right - 16)
        #expect(end > right - 30)
        let en = Locale(identifier: "en_US")
        #expect(MacAgentPanePresenter.messageAge(at: sent, now: now, locale: en) == "18 minutes ago")
        #expect(MacAgentPanePresenter.messageAge(at: now - 30_000, now: now, locale: en) == "just now")
        #expect(MacAgentPanePresenter.messageAge(at: now - 26 * 3_600_000, now: now, locale: en) == "yesterday")
        let details = try laid("u1-details")
        let toggle = try #require(details.controls.first { $0.action == "toggle" })
        let word = try #require(details.glyphs.first)
        let onWord = CGPoint(x: CGFloat(word.x) + 1, y: CGFloat(word.y) - 4)
        #expect(details.hoverInk(at: onWord, hovered: 0) == toggle.hoverInk)
        #expect(toggle.hoverInk != TranscriptPalette.clear)
        #expect(toggle.hoverInk != word.color)
        #expect(details.hoverInk(at: onWord, hovered: nil) == nil)
    }
}
