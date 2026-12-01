@testable import CmuxNextApp
import Foundation
import Testing

@MainActor @Suite
struct CloudChatHandshakeTests {
    /// A Cloud chat's handshake answers before its credential restore does: the restore reaches the
    /// machine (and waits out a down link), and the page draws nothing of the chat until the handshake
    /// answers, so awaiting it held every Cloud chat on a spinner a local chat never showed. The restore
    /// still runs, for the session the handshake names.
    @Test(.timeLimit(.minutes(1))) func aCloudChatsHandshakeDoesNotWaitForItsCredentialRestore() async throws {
        let release = AsyncStream<Void>.makeStream()
        let restored = AsyncStream<String>.makeStream()
        var host = AgentTabRemoteHost(surface: 7, session: "s-cloud", machine: "devbox", hostID: "devbox", endpoint: { throw CancellationError() })
        host.restoreCloudCredential = { surface, session in
            restored.continuation.yield("\(surface)/\(session)")
            // Held until the handshake answered: a handshake that awaited this would never return.
            for await _ in release.stream { break }
            restored.continuation.finish()
        }
        let handshake = try await host.handshake(sessionId: nil)
        #expect(handshake.sessionId == "s-cloud")
        release.continuation.yield()
        var seen: [String] = []
        for await value in restored.stream { seen.append(value) }
        #expect(seen == ["7/s-cloud"])
    }
}
