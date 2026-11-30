@testable import CmuxNextApp
import CmuxNextSettings
import Foundation
import Testing

/// The changelog page's replies are encoded off the main actor. After a relaunch, the Updated card asks for the notes of
/// every build the update spans, and encoding and re-parsing them on main held the restored window's first frames for
/// about 540 ms (relaunch-shift sample, ask-f9684bc5a1; Leo, paraphrased: "the loading after restarting is really bad").
@MainActor @Suite struct ChangelogReplyOffMainTests {
    /// Encodes whether its encoding ran on the main thread.
    struct WhereEncoded: Encodable, Sendable {
        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(["mainThread": Thread.isMainThread])
        }
    }

    @Test func replyEncodesOffTheMainThread() async throws {
        MainActor.preconditionIsolated()
        let reply = try await ChangelogPageProvider.json(WhereEncoded())
        #expect(reply["mainThread"]?.boolValue == false)
    }
}
