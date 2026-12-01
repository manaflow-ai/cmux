import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// The sidebar hover card's usage row (cmux#28773) reads the chat's `usageStats` from the app's
/// turn-state watch. A plain `_acpmux/watch` list carries acpmux's last usage pass, or none when
/// nothing asked since acpmux started, so the row stayed empty or stale. The watch now asks once
/// per connection with `usage: true` (`_acpmux/sessions`, id 3) and lays those numbers over the
/// chats it lists; each turn end then brings its own over `_acpmux/session_changed`.
@MainActor
struct HoverCardUsageReadTests {
    static let host = "install:hover-usage"

    static let stats: [String: Any] = ["contextTokens": 312_000, "contextWindow": 1_000_000, "costUsd24h": 1_420.5,
                                       "updatedAt": 1_761_800_000_000]

    static func chat(_ session: String) -> AgentSessionRef { AgentSessionRef(host: host, session: session, harness: "claude") }

    @Test func theWatchAsksForEveryChatsUsageOnceWhenItConnects() throws {
        let reads = Self.requests().filter { $0["method"] as? String == "_acpmux/sessions" }
        #expect(reads.count == 1, "one usage read per connection, never one per change")
        let params = try #require(reads.first?["params"] as? [String: Any])
        #expect(params["usage"] as? Bool == true)
        #expect((reads.first?["id"] as? NSNumber)?.intValue == 3)
        // The watch itself stays a plain list: its pushes never wait on a usage pass.
        let watch = try #require(Self.requests().first { $0["method"] as? String == "_acpmux/watch" })
        #expect((watch["params"] as? [String: Any])?["usage"] == nil)
    }

}
