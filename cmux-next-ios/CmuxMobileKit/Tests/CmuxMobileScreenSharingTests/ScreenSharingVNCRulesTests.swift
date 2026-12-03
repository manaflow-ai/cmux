#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileScreenSharing

/// The RFB handshake's rules on the phone: CmuxVNC asks them over an injected channel, and without
/// one every Screen Sharing session (a Mac's or the demo desktop) fails with "no VNC rules channel".
/// ``ScreenSharingVNCRules`` is that channel, answered by cmux-vnc through the link FFI's `vnc_json`.
@Suite struct ScreenSharingVNCRulesTests {
    @Test func theRulesAreInstalledAndAnswerFromRust() throws {
        let rules = ScreenSharingVNCRules.rules
        #expect(rules.installed)

        struct Keysym: Decodable { var keysym: UInt32? }
        // HID usage 4 is the A key: keysym `a` (0x61), as vnc.rs's Rust test answers.
        let a = try #require(rules.ask("vnc_keysym", ["hidUsage": 4], as: Keysym.self))
        #expect(a.keysym == 97)

        // The handshake's first op: a 3.8 server's banner is answered at 3.8.
        struct Version: Decodable { var serverMinor: Int, minor: Int, reply: Data }
        let banner = Data("RFB 003.008\n".utf8)
        let version = try #require(rules.ask("vnc_version", ["banner": banner], as: Version.self))
        #expect(version.serverMinor == 8)
        #expect(version.minor == 8)
        #expect(version.reply == banner)
    }

    @Test func anUnknownOpHasNoAnswer() {
        struct Anything: Decodable {}
        #expect(ScreenSharingVNCRules.rules.ask("vnc_nope", [String: Int](), as: Anything.self) == nil)
    }
}
#endif
