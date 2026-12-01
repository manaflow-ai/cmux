import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The app's pane answers its read-only peer status request from the existing
/// unix socket, preserving the daemon's cached minute reading without making
/// the WebSocket's LocalApp reply expose it.
struct AgentPaneTransportStatusTests {

    @Test func closingTheConnectionDropsLateStatusReplies() throws {
        let old = try Self.socket()
        #expect(old.statusRead.begin())
        old.close(code: 1000, reason: "reconnect", error: nil)
        old.receiveLocalReply(#"{"jsonrpc":"2.0","id":1,"result":{"peers":[]}}"#)
        #expect(old.queuedFrames == 0)
        let replacement = try Self.socket()
        #expect(replacement.statusRead.begin())
        old.statusRead.end()
        #expect(!replacement.statusRead.begin())
        replacement.statusRead.end()
    }

}

