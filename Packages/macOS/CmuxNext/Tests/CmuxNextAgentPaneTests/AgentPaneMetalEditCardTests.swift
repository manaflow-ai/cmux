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
}
