import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cx-fcaq's "Approve its requests in that app" line says where to approve, so it shows only on
/// another install's daemon while the shown chat has a request waiting; a chat with nothing to
/// approve has no floating line over its transcript (Leo, 2026-11-01: "yuck more garbage"). A
/// waiting request is any of them: a tool permission (Bash, Edit), a question or a group member.
struct AgentPaneOtherInstallNoticeTests {
    private static let nonce = String(repeating: "a", count: 64)
    private static let instance = String(repeating: "c", count: 32)

    @Test func showsOnlyOnAnotherInstallWithARequestWaiting() {
        #expect(AgentPaneView.showsOtherInstallNotice(otherInstall: true, requestWaiting: true))
        #expect(!AgentPaneView.showsOtherInstallNotice(otherInstall: true, requestWaiting: false))
        #expect(!AgentPaneView.showsOtherInstallNotice(otherInstall: false, requestWaiting: true))
        #expect(!AgentPaneView.showsOtherInstallNotice(otherInstall: false, requestWaiting: false))
    }

}
