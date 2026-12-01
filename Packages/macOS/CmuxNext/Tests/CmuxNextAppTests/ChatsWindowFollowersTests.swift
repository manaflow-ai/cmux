@testable import CmuxNextAgentPane
import Foundation
import Testing

    /// Followers that came and went cost nothing later: a window holds only its live ones after its next message.
    @Test func aBatchOfMessagesRunsOnlyLiveFollowers() throws {
        let (windows, generation) = try Self.opened("test.batch")
        let window = windows.window("test.batch")
        final class Owner {}
        for _ in 0..<10_000 { window.follow(Owner()) { _ in Issue.record("a follower whose owner is gone ran") } }
        let owner = Owner()
        var calls = 0
        window.follow(owner) { _ in calls += 1 }
        windows.apply(.init(window: "test.batch", generation: generation, revision: 1, full: true, keys: ["codex:1"], rows: [Self.row(1)]))
        for revision in 2...2_000 {
            windows.apply(.init(window: "test.batch", generation: generation, revision: UInt64(revision), full: false,
                                keys: ["codex:1"], rows: []))
        }
        #expect(calls == 2_000, "one call per message applied alone")
        #expect(window.followerCounts.live == 1 && window.followerCounts.held == 1, "\(window.followerCounts)")
        withExtendedLifetime(owner) {}
    }
}
