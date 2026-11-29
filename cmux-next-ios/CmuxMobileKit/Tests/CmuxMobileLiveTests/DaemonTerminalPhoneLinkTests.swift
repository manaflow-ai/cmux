import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone half of `phone-open-link` (#56625) was taken back by #68290 (cmux#66923, the iOS
/// owner's undo): the phone does not list `phone-open-link-v1`, so the Mac's daemon opens a link a
/// program asks a browser for on the Mac, and a stray `phone-open-link` reaches no screen.
@MainActor @Suite struct DaemonTerminalPhoneLinkTests {
    final class Box { var events: [TerminalSessionEvent] = [] }

    @Test func aPushedLinkFromAnOlderDaemonReachesNoScreen() {
        let session = DaemonTerminalSession(surface: 7) { throw LinkError(code: "unused", message: "") }
        let box = Box()
        session.start { box.events.append($0) }
        session.handle(FakeTerminalDaemon.line([
            "event": "phone-open-link", "terminal_id": "term_0123456789abcdef0123456789abcdef",
            "url": "https://github.com/login/device",
        ]))
        #expect(box.events.isEmpty, "\(box.events)")
    }

    @Test func aPushedLinkWithNoURLOpensNothing() {
        var parser = DaemonTerminalEventParser(surface: 7)
        #expect(parser.parse(FakeTerminalDaemon.line(["event": "phone-open-link", "terminal_id": "term_x"])).isEmpty)
    }

    @Test func theAttachChannelDoesNotAskForPushedLinks() {
        #expect(!DaemonTerminalSession.capabilities(agentCLIHybrid: false).contains("phone-open-link-v1"))
        #expect(!DaemonTerminalSession.capabilities(agentCLIHybrid: true).contains("phone-open-link-v1"))
    }
}
