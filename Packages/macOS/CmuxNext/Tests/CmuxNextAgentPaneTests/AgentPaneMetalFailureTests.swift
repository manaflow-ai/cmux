import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// A failed turn's card at the record boundary, as React's TurnFailure draws it (verify bc01a068 typed-light: React
/// showed Sign in again, Use an API key, Retry, Switch model and "Failed after 1s"; Metal Switch model, Use an API
/// key and "Failed after 2s").
@Suite("Metal transcript failure card")
struct AgentPaneMetalFailureTests {
    static func failedTurn(harness: String, logins: Set<String>, durationMs: Double) -> AgentPaneMetalRecords {
        var records = AgentPaneMetalRecords(harness: harness)
        records.logins = logins
        for record: [String: Any] in [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hello"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "mux", "kind": "turn_result", "at": 2900.0,
             "msg": ["status": "failed", "durationMs": durationMs, "errorText": "Request failed with status 403 Forbidden"]],
        ] { _ = records.take(record) }
        return records
    }

    /// The card's buttons' labels in order, from its fields (`id=label=primary`, tab-separated).
    static func buttons(_ records: AgentPaneMetalRecords) throws -> [String] {
        let card = try #require(records.items.first { $0.id.hasPrefix("failure-") })
        let spec = MacAgentPaneMarks.plainTitle(card.title).split(separator: Character(MacAgentPaneMarks.field),
                                                                   omittingEmptySubsequences: false)[2]
        return spec.split(separator: "\t").map { String($0.split(separator: "=")[1]) }
    }

    @Test func aRefusedCredentialWithALoginLeadsWithSignInAgain() throws {
        let records = Self.failedTurn(harness: "claude", logins: ["claude"], durationMs: 1900)
        #expect(try Self.buttons(records) == ["Sign in again", "Use an API key", "Retry", "Switch model"])
    }

    @Test func withNoLoginSwitchModelLeadsAndNoRetry() throws {
        #expect(try Self.buttons(Self.failedTurn(harness: "claude", logins: [], durationMs: 1900))
            == ["Switch model", "Use an API key"])
        // Use an API key is only for the built-in claude and codex (`localApiKeyLogin`).
        #expect(try Self.buttons(Self.failedTurn(harness: "parity", logins: ["parity"], durationMs: 1900))
            == ["Sign in again", "Retry", "Switch model"])
    }

    @Test func eachKindKeepsReactsOrder() {
        func labels(_ kind: AgentPaneMetalFailure.Kind) -> [String] {
            AgentPaneMetalFailure.actions(kind, canLogin: false, apiKey: false).map(\.label)
        }
        #expect(labels(.contextFull) == ["Compact", "Retry"])
        #expect(labels(.rateLimited) == ["Retry", "Switch model"])
        #expect(labels(.unreachable) == ["Retry", "Switch model"])
        #expect(labels(.other) == ["Retry"])
        #expect(AgentPaneMetalFailure.actions(.rateLimited, canLogin: false, apiKey: false).map(\.primary) == [true, false])
    }

    /// Once the chat goes on past a failed turn, its card is history (turns.ts `markRecovered`): an older failed turn
    /// keeps only its "Failed after" row, and one that showed nothing but its prompt keeps no footer either (verifier
    /// on 7ca739a: React drew only "Failed after 0s" above later turns, Metal the whole card).
    @Test func anOlderFailedTurnDropsItsCardOnceTheChatGoesOn() throws {
        var records = Self.failedTurn(harness: "claude", logins: [], durationMs: 400)
        #expect(records.items.contains { $0.id.hasPrefix("failure-") && $0.title != MacAgentPaneMarks.hidden })
        // A new prompt alone is not going on: the card stays until the agent answers.
        _ = records.take(["seq": 4, "dir": "mux", "kind": "user_message", "at": 3000.0, "msg": ["text": "Again"]])
        _ = records.take(["seq": 5, "dir": "mux", "kind": "turn_started", "at": 3001.0])
        #expect(records.items.contains { $0.id == "failure-3" && $0.title != MacAgentPaneMarks.hidden })
        let answer: [String: Any] = ["update": ["sessionUpdate": "agent_message_chunk",
                                                "content": ["type": "text", "text": "ok"]]]
        _ = records.take(["seq": 6, "dir": "in", "kind": "agent_message_chunk", "at": 3100.0,
                          "msg": ["method": "session/update", "params": answer]])
        _ = records.take(["seq": 7, "dir": "mux", "kind": "turn_result", "at": 3200.0,
                          "msg": ["status": "completed", "durationMs": 199.0]])
        let card = try #require(records.items.first { $0.id == "failure-3" })
        let footer = try #require(records.items.first { $0.id == "footer-3" })
        #expect(card.title == MacAgentPaneMarks.hidden)
        #expect(MacAgentPaneMarks.plainTitle(footer.title).dropFirst().split(separator: Character(MacAgentPaneMarks.field)) == ["footer-rest", "quiet"])
        #expect(records.items.contains { MacAgentPaneMarks.plainTitle($0.title).hasPrefix("Failed after 0s") })
        // Its row keeps React's room under it: 67 from the line's top to the next prompt's bubble (19 to the fold's
        // end, the quiet footer's 16, the prompt's 32), which the app draws as 52 px from the label's bottom to the
        // bubble on both halves (verify on 558bb23 p-failed-older-gap; on ea00197, with no footer room, 41 against 57).
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems(records.items)
        func block(_ id: String) throws -> Int {
            document.firstBlock(ofItem: try #require(records.items.firstIndex { $0.id == id }))
        }
        // The hidden card lays out empty, so it is estimated empty too: rows above the viewport keep their tops.
        #expect(document.estimate(try block("failure-3")) == 0)
        // Tops read before the rows above are laid out are estimates; the pane lays out what it shows.
        for index in 0..<document.blockCount { _ = document.laidBlock(index) }
        let fold = try block(#require(records.items.first { MacAgentPaneMarks.plainTitle($0.title).hasPrefix("Failed after 0s") }).id)
        let line = document.top(of: fold) + Double(try #require(document.laidBlock(fold).block.lines.first).top)
        let prompt = try block("u4")
        let bubble = document.top(of: prompt) + Double(try #require(document.laidBlock(prompt).block.rects.map(\.rect.minY).min()))
        let footerTop = document.top(of: try block("footer-3"))
        #expect(abs(bubble - line - 67) < 0.5, "line \(line) bubble \(bubble) footer \(footerTop)")
    }

    /// The fold's time is whole seconds floored, as React's `formatDuration`.
    @Test func theFoldFloorsItsSeconds() throws {
        let fold = try #require(Self.failedTurn(harness: "claude", logins: [], durationMs: 1900).items.first {
            $0.id.hasPrefix("fold-")
        })
        #expect(MacAgentPaneMarks.plainTitle(fold.title).hasPrefix("Failed after 1s"))
    }
}
