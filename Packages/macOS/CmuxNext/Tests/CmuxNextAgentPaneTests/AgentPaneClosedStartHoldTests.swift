import Foundation
import CmuxNextCompat
import Testing
@testable import CmuxNextAgentPane

/// cmux#63348, at the relay boundary (the page's frames into ``AgentPaneTransport``, out to the acpmux
/// stand-in): a `session/new` the daemon had not answered when the pane's socket ended held the tab
/// for good (``AcpmuxPaneReplacements``), so every Cloud start in it was refused at once as "A chat is
/// already starting in this tab" and its prompt never ran. On a loaded Mac the pane's socket drops
/// often (`socket failed … NSPOSIXErrorDomain 57`). Once that socket is closed and read to the end,
/// its start can be answered to no one, and the tab takes a Cloud start again.
@Suite(.serialized)
@MainActor
struct AgentPaneClosedStartHoldTests {

    @Test func aStartUnansweredWhenTheDaemonClosedTheSocketNoLongerHoldsTheTab() async throws {
        let pane = try await AgentPaneSlowStartPromptTests.pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(atPath: pane.folder) }
        let socket = try await Self.startOut(pane)

        pane.server.pushThenClose([], to: 0)
        await socket.untilClosed()
        #expect(!pane.transport.replacements.holds, "a start no answer can reach held the tab after its socket closed")
        #expect(pane.transport.replacements.beginSandbox())
    }

}
