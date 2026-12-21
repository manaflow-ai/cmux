import Foundation
import Testing
@testable import CmuxNextDaemon

/// `password-input-v1`: the daemon's attach line for a terminal's password prompt becomes a view event.
@Suite struct TerminalPasswordInputDecodingTests {
    private let surface = SurfaceID(rawValue: 7)

    private func line(surface: Int = 7, active: Bool) -> Data {
        Data(#"{"event":"password-input","surface":\#(surface),"active":\#(active)}"#.utf8)
    }

    @Test func thePromptAndItsEndAreViewEvents() {
        #expect(TerminalAttachment.decodeAttachEvent(name: "password-input", line: line(active: true), surface: surface)
            == .passwordInput(true))
        #expect(TerminalAttachment.decodeAttachEvent(name: "password-input", line: line(active: false), surface: surface)
            == .passwordInput(false))
    }

    @Test func anotherTerminalsPromptIsNotThisViews() {
        #expect(TerminalAttachment.decodeAttachEvent(name: "password-input", line: line(surface: 8, active: true),
                                                     surface: surface) == nil)
    }
}
