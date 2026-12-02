import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

/// An attach asks the Mac not to wait for its log load (`waitLogs: false`) only with
/// `AcpmuxSessionSource.skipLogWaitKey` on; off, the params are what they were.
@MainActor @Suite struct AttachSkipsLogWaitTests {
    typealias Source = AcpmuxSessionSource

    @Test func offLeavesTheParamsAsTheyWere() {
        for read in [Source.CatchUpRead(sessionID: "s", after: 0), Source.CatchUpRead(sessionID: "s", after: 12)] {
            let params = Source.attachParams(read, kinds: .null, skipLogWait: false)
            #expect(params["waitLogs"] == nil)
        }
    }

    @Test func onAsksNoLogWaitOnOpenAndReattach() {
        for read in [Source.CatchUpRead(sessionID: "s", after: 0), Source.CatchUpRead(sessionID: "s", after: 12)] {
            let params = Source.attachParams(read, kinds: .null, skipLogWait: true)
            #expect(params["waitLogs"] == .bool(false))
            #expect(params["sessionId"] == .string("s"))
        }
    }
}
