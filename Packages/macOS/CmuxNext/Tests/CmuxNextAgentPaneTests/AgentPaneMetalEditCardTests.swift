import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The Metal transcript's edit card at the acpmux record boundary: an ACP diff in a `tool_call`, the card's lines out.
@Suite("Metal transcript edit card")
struct AgentPaneMetalEditCardTests {
    /// A replaced run reads removed lines then added ones, as git and the React pane order it (verifier on 9fd0e4a:
    /// Metal drew the added lines first).
    @Test func aReplacedRunReadsRemovedThenAdded() throws {
        let diff: [String: Any] = [
            "type": "diff", "path": "src/layout.rs",
            "oldText": "use a;\nstruct Atlas;\nfn layout() {}\nend",
            "newText": "use a;\nif lines.is_empty() {\n}\nend",
        ]
        let update: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "edit-1", "kind": "edit", "status": "completed",
            "title": "Edit layout.rs", "content": [diff],
        ]
        let params: [String: Any] = ["update": update]
        let msg: [String: Any] = ["params": params]
        var records = AgentPaneMetalRecords()
        _ = records.take(["seq": 7, "dir": "agent", "kind": "session_update", "msg": msg])
        let card = try #require(records.items.first { $0.kind == .diff })
        let changed = String(decoding: card.text, as: UTF8.self).split(separator: "\n").filter {
            ($0.hasPrefix("-") || $0.hasPrefix("+")) && !$0.hasPrefix("---") && !$0.hasPrefix("+++")
        }
        #expect(changed == ["-struct Atlas;", "-fn layout() {}", "+if lines.is_empty() {", "+}"])
    }

    /// A turn that edited `src/layout.rs` and replied, with the card opened when `opened` holds its id.
    static func editedTurn(opened: Set<String> = [], added: String = "if lines.is_empty() {",
                           path: String = "src/layout.rs") -> AgentPaneMetalRecords {
        let diff: [String: Any] = [
            "type": "diff", "path": path,
            "oldText": "use a;\nstruct Atlas;\nend", "newText": "use a;\n\(added)\n}\nend",
        ]
        func update(_ update: [String: Any]) -> [String: Any] { ["params": ["update": update] as [String: Any]] }
        var records = AgentPaneMetalRecords(opened: opened)
        for record: [String: Any] in [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Fix the layout"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "agent", "kind": "session_update",
             "msg": update(["sessionUpdate": "tool_call", "toolCallId": "edit-1", "kind": "edit", "status": "completed",
                            "title": "Edit layout.rs", "content": [diff]])],
            ["seq": 4, "dir": "agent", "kind": "session_update",
             "msg": update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Done."]])],
            ["seq": 5, "dir": "mux", "kind": "turn_result", "at": 3000.0, "msg": ["status": "completed", "durationMs": 2000.0]],
        ] { _ = records.take(record) }
        return records
    }

    /// The footer under an edit card keeps React's room under the card (its icons 30 under it, verify 9fd0e4ac).
    @Test func theFooterUnderAnEditCardKeepsTheCardsRoom() throws {
        let records = Self.editedTurn()
        let card = try #require(records.items.firstIndex { $0.id == "edit-cedit-1" })
        let footer = try #require(records.items.indices.last { records.items[$0].id.hasPrefix("reply-footer-") })
        #expect(footer == card + 1)
        #expect(records.items[footer].title.split(separator: Character(MacAgentPaneMarks.field)).dropFirst().first == "card")
    }

    /// The file row folds the card's diff and Wrap lines wraps it: flags in the card's title, its open mark kept.
    @Test func theFileRowAndWrapChangeTheCardsFlags() throws {
        var records = Self.editedTurn(opened: ["edit-cedit-1"])
        func card() throws -> TranscriptItem { try #require(records.items.first { $0.id == "edit-cedit-1" }) }
        func flags() throws -> String { MacAgentPanePresenter.editFlags(try card()) }
        #expect(try flags() == "")
        #expect(records.toggle("file:edit-cedit-1").count == 1)
        #expect(try flags() == "f")
        _ = records.toggle("wrapdiff:edit-cedit-1")
        #expect(try flags() == "fw")
        _ = records.toggle("file:edit-cedit-1")
        #expect(try flags() == "w")
        #expect(MacAgentPaneMarks.isOpenTitle(try card().title))
        #expect(try card().title.hasPrefix("Edited layout.rs\u{1F}+2\u{1F}-1"))
    }

    /// Opened, the card draws React's file row (path, counts, Wrap, Copy, Open) and hides the patch's `---`, `+++` and
    /// first `@@` lines as React does (verify 9fd0e4ac diff-open-dark); folded, its lines draw nothing.
    @Test func anOpenedCardDrawsItsFileRowNotThePatchHeaders() throws {
        var records = Self.editedTurn(opened: ["edit-cedit-1"])
        let card = try #require(records.items.first { $0.id == "edit-cedit-1" })
        func laid(_ card: TranscriptItem) -> [LaidBlock] {
            let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
            document.setItems([card])
            return (0..<document.blockCount).map { document.laidBlock($0).block }
        }
        let blocks = laid(card)
        let text = blocks.map(\.text).joined(separator: "\n")
        #expect(!text.contains("--- a/") && !text.contains("+++ b/") && !text.contains("@@"))
        #expect(text.contains("if lines.is_empty() {") && text.contains("struct Atlas;"))
        // Each block is laid out with only its own line (verify on 1bcf4153: no path on the row, the first `@@`
        // drawn, no syntax colours): the path comes from the card's title, what a line is from its block.
        let actions = Set(blocks.flatMap { $0.controls.map(\.action) })
        #expect(actions.isSuperset(of: ["toggle-file", "wrap-diff", "copy-diff", "open-changes:src/layout.rs"]))
        #expect(blocks.contains { $0.controls.contains { $0.action == "toggle-file" && $0.label.hasPrefix("src/layout.rs +") } })
        let added = try #require(blocks.first { $0.text.contains("if lines.is_empty() {") })
        #expect(Set(added.glyphs.map(\.color)).count > 1)
        _ = records.toggle("file:edit-cedit-1")
        let folded = laid(try #require(records.items.first { $0.id == "edit-cedit-1" }))
        #expect(folded.dropFirst().allSatisfy { $0.glyphs.isEmpty && $0.text.isEmpty })
    }

    /// A file ending in a newline ends on its last line: no blank context line after it (verify on 37e419be: Metal's
    /// card drew an empty line at its bottom, 17 px taller than React's).
    @Test func aFinalNewlineDrawsNoBlankLastLine() {
        let patch = AgentPaneMetalRecords.unifiedDiff(path: "a.rs", old: "use a;\nstruct Atlas;\n", new: "use a;\nstruct Atlas {}\n")
        #expect(patch == "--- a/a.rs\n+++ b/a.rs\n@@ -1,2 +1,2 @@\n use a;\n-struct Atlas;\n+struct Atlas {}")
    }

    /// Unwrapped, a line longer than the card stops at its edge, as React's card scrolls it inside; Wrap lines wraps it.
    @Test func aLongLineStopsAtTheCardsEdge() throws {
        let long = "let label = " + String(repeating: "format!(lines.len()); ", count: 30)
        var records = Self.editedTurn(opened: ["edit-cedit-1"], added: long)
        func line() throws -> LaidBlock {
            let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
            document.setItems([try #require(records.items.first { $0.id == "edit-cedit-1" })])
            let blocks = (0..<document.blockCount).map { document.laidBlock($0).block }
            return try #require(blocks.first { $0.text.hasPrefix("let label") })
        }
        let clipped = try line()
        #expect(clipped.sideways.map { $0.rect.maxX == 700 - 16 && $0.reach > 100 } == true)
        _ = records.toggle("wrapdiff:edit-cedit-1")
        #expect(try line().lines.count > 1)
    }

    #if DEBUG
    /// Copy diff copies React's `editPatch`: the git header, then the file's `---`, `+++` and hunks.
    @MainActor @Test func copyDiffCopiesTheFilesPatch() throws {
        let card = try #require(Self.editedTurn().items.first { $0.id == "edit-cedit-1" })
        let patch = AgentPaneMetalControls.patch(card.text)
        #expect(patch.hasPrefix("diff --git a/src/layout.rs b/src/layout.rs\n--- a/src/layout.rs\n+++ b/src/layout.rs\n@@ -1,3 +1,4 @@\n"))
        #expect(patch.hasSuffix(" end\n"))
    }
    #endif
}
