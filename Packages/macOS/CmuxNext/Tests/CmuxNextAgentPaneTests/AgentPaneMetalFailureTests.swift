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

    /// The fold's time is whole seconds floored, as React's `formatDuration`.
    @Test func theFoldFloorsItsSeconds() throws {
        let fold = try #require(Self.failedTurn(harness: "claude", logins: [], durationMs: 1900).items.first {
            $0.id.hasPrefix("fold-")
        })
        #expect(MacAgentPaneMarks.plainTitle(fold.title).hasPrefix("Failed after 1s"))
    }
}
