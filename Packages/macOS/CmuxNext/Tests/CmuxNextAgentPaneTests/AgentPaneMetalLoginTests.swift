import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// A refused credential's Sign in again at the feed boundary: the frames the transport hands the page in, the card
/// out. The login command comes in the page's `_acpmux/harness/health` reply, a frame with no `seq` and no `events`
/// (verify on 7ca739a: the feed dropped it unread, and Metal's card showed Switch model and Use an API key where React's
/// showed Sign in again, Use an API key, Retry and Switch model).
@Suite("Metal transcript login")
struct AgentPaneMetalLoginTests {
    static func frame(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test(.timeLimit(.minutes(1)))
    func theHealthReplysLoginGivesTheCardSignInAgain() async throws {
        let (cards, sink) = AsyncStream.makeStream(of: [String].self)
        let feed = AgentPaneMetalFeed { change, _ in
            guard case .reset(let items, _) = change else { return }
            // The card's buttons' labels in order, from its fields (`id=label=primary`, tab-separated).
            let card = items.first { $0.id.hasPrefix("failure-") }.map { MacAgentPaneMarks.plainTitle($0.title) } ?? ""
            let fields = card.split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
            let specs = fields.count > 2 ? fields[2].split(separator: "\t") : []
            sink.yield(specs.map { String($0.split(separator: "=")[1]) })
        }
        let events: [[String: Any]] = [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hello"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "mux", "kind": "turn_result", "at": 2900.0,
             "msg": ["status": "failed", "durationMs": 1900.0, "errorText": "Request failed with status 403 Forbidden"]],
        ]
        feed.take([try Self.frame(["id": 1, "jsonrpc": "2.0", "result": ["events": events]])], session: "s1", harness: "claude")
        // The health reply as acpmux sends it (no seq, no events), and the catalog's, whose `harnesses` is a map.
        feed.take([
            try Self.frame(["id": 2, "jsonrpc": "2.0", "result": ["harnesses": ["claude": ["family": "claude"]],
                                                                  "catalog": ["harnesses": [["id": "claude"]]]]]),
            try Self.frame(["id": 3, "jsonrpc": "2.0", "result": ["harnesses": [
                ["id": "parity", "auth": "unknown", "login": NSNull()],
                ["id": "claude", "auth": "signedOut", "login": "claude auth login"],
            ]]]),
        ], session: "s1", harness: "claude")
        var seen: [[String]] = []
        for await buttons in cards {
            seen.append(buttons)
            if buttons.first == "Sign in again" { break }
        }
        #expect(seen.first == ["Switch model", "Use an API key"])
        #expect(seen.last == ["Sign in again", "Use an API key", "Retry", "Switch model"])
    }

    /// The card follows the health check live, as React's `chatLoginCommand` reads the newest health row: a check
    /// that no longer reports a login takes Sign in again and Retry off the card, and one that reports it again puts
    /// them back (verify at 534fcb5: React showed Switch model and Use an API key for a while, Metal kept all four).
    @Test(.timeLimit(.minutes(1)))
    func theCardFollowsTheNewestHealthCheck() async throws {
        let (cards, sink) = AsyncStream.makeStream(of: [String].self)
        let feed = AgentPaneMetalFeed { change, _ in
            guard case .reset(let items, _) = change else { return }
            let card = items.first { $0.id.hasPrefix("failure-") }.map { MacAgentPaneMarks.plainTitle($0.title) } ?? ""
            let fields = card.split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
            let specs = fields.count > 2 ? fields[2].split(separator: "\t") : []
            sink.yield(specs.map { String($0.split(separator: "=")[1]) })
        }
        let events: [[String: Any]] = [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hello"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "mux", "kind": "turn_result", "at": 2900.0,
             "msg": ["status": "failed", "durationMs": 1900.0, "errorText": "Request failed with status 403 Forbidden"]],
        ]
        feed.take([try Self.frame(["id": 1, "jsonrpc": "2.0", "result": ["events": events]])], session: "s1", harness: "claude")
        func health(_ id: Int, login: Any) throws -> String {
            try Self.frame(["id": id, "jsonrpc": "2.0", "result": ["harnesses": [
                ["id": "claude", "auth": "signedOut", "login": login],
            ]]])
        }
        let four = ["Sign in again", "Use an API key", "Retry", "Switch model"], two = ["Switch model", "Use an API key"]
        var seen: [[String]] = []
        var step = 0
        for await buttons in cards {
            seen.append(buttons)
            // Each change is sent once the card shows the one before it.
            if step == 0, buttons == two { step = 1; feed.take([try health(2, login: "claude auth login")], session: "s1", harness: "claude") }
            else if step == 1, buttons == four { step = 2; feed.take([try health(3, login: NSNull())], session: "s1", harness: "claude") }
            else if step == 2, buttons == two { step = 3; feed.take([try health(4, login: "claude auth login")], session: "s1", harness: "claude") }
            else if step == 3, buttons == four { break }
        }
        #expect(step == 3, "cards seen: \(seen)")
    }

    #if DEBUG
    /// Switching to a kept chat: its tail's summary names its harness, so the first frame's card already says
    /// "Claude Code's" (verify on 7ca739a sw5-card: "The agent's credentials" with only Switch model, a frame early).
    @Test(.timeLimit(.minutes(1)))
    func aKeptChatsFirstFrameNamesItsHarness() async throws {
        let (sentences, sink) = AsyncStream.makeStream(of: String.self)
        let feed = AgentPaneMetalFeed { change, _ in
            guard case .reset(let items, _) = change else { return }
            let card = items.first { $0.id.hasPrefix("failure-") }.map { MacAgentPaneMarks.plainTitle($0.title) } ?? ""
            sink.yield(card.split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
                .dropFirst().first.map(String.init) ?? "")
        }
        feed.take([try Self.frame(["id": 1, "jsonrpc": "2.0", "result": ["events": [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hi"]],
        ]]])], session: "other", harness: "parity")
        let tail: [String: Any] = ["summary": ["harness": "claude", "sessionId": "s2"], "events": [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hello"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "mux", "kind": "turn_result", "at": 2900.0,
             "msg": ["status": "failed", "durationMs": 1900.0, "errorText": "Request failed with status 403 Forbidden"]],
        ]]
        let batch = try #require(AgentPaneMetalSide.tailBatch(tail))
        #expect(batch.harness == "claude")
        feed.take([batch.frame], session: "s2", harness: batch.harness)
        var first: String?
        for await sentence in sentences where !sentence.isEmpty { first = sentence; break }
        #expect(first == "The provider refused Claude Code\u{2019}s credentials (403).")
    }
    #endif
}
