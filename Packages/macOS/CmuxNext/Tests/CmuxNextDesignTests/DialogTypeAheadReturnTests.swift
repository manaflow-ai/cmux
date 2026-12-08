import AppKit
@testable import CmuxNextDesign
import Testing

/// #74398: Close Workspace's question could not be answered with Return. Its question comes up a daemon read
/// after the press, so Return was turned off for it (#22846) lest a Return typed on in the terminal confirm it.
/// Now every dialog takes Return for its default button and shows the ⏎ keycap, and the dialog itself
/// refuses the type-ahead: a Return whose key-down came before the dialog showed, or a held Return's
/// repeats, press nothing. A Return typed once the dialog shows presses the default button.
@MainActor @Suite struct DialogTypeAheadReturnTests {
    nonisolated static let close = CmuxDialogSpec(title: "Close “api”?", lines: ["vim is still running."], buttons: [
        .cancel(), CmuxDialogButton(id: "close", title: "Close", role: .default),
    ])

    private static func shown() -> (CmuxDialogPresentation, () -> [String]) {
        var pressed: [String] = []
        let dialog = CmuxDialogPresentation.standalone(close) { pressed.append($0) }
        return (dialog, { pressed })
    }

    private static func key(_ characters: String, code: UInt16, at timestamp: TimeInterval, repeat isARepeat: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: isARepeat, keyCode: code))
    }

    @Test func aReturnTypedBeforeTheDialogShowedPressesNothing() throws {
        let (dialog, pressed) = Self.shown()
        for code: UInt16 in [36, 76] { // Return and the keypad's Enter
            let early = try Self.key("\r", code: code, at: dialog.shownAt - 0.05)
            #expect(dialog.isTypedAheadReturn(early))
            #expect(dialog.handle(early), "the type-ahead went on to the view under the dialog")
        }
        #expect(pressed().isEmpty, "a Return typed before the question confirmed it: \(pressed())")
    }

    @Test func aHeldReturnsRepeatsPressNothing() throws {
        let (dialog, pressed) = Self.shown()
        let held = try Self.key("\r", code: 36, at: dialog.shownAt + 1, repeat: true)
        #expect(dialog.isTypedAheadReturn(held))
        #expect(dialog.handle(held))
        #expect(pressed().isEmpty)
    }

    @Test func aReturnTypedOnceTheDialogShowsPressesTheDefaultButton() throws {
        let (dialog, pressed) = Self.shown()
        let typed = try Self.key("\r", code: 36, at: dialog.shownAt + 0.2)
        #expect(!dialog.isTypedAheadReturn(typed))
        #expect(dialog.handle(typed))
        #expect(pressed() == ["close"])
    }

    /// A posted Return with no timestamp, or one off the uptime clock (macOS 27 CGEvents), is not type-ahead.
    @Test(arguments: [0, -1] as [TimeInterval])
    func aReturnWithNoUsableTimestampStillPresses(_ offset: TimeInterval) throws {
        let (dialog, pressed) = Self.shown()
        let stamp = offset == 0 ? 0 : dialog.shownAt - CmuxDialogPresentation.typeAheadWindow - 1
        let posted = try Self.key("\r", code: 36, at: stamp)
        #expect(!dialog.isTypedAheadReturn(posted))
        #expect(dialog.handle(posted))
        #expect(pressed() == ["close"])
    }

    @Test func escapeTypedAheadStillCancels() throws {
        let (dialog, pressed) = Self.shown()
        let early = try Self.key("\u{1b}", code: 53, at: dialog.shownAt - 0.05)
        #expect(!dialog.isTypedAheadReturn(early))
        #expect(dialog.handle(early))
        #expect(pressed() == ["cancel"])
    }

    @Test func theCloseButtonShowsTheReturnKeycap() throws {
        let (dialog, _) = Self.shown()
        let closeButton = try #require(Self.close.buttons.last)
        #expect(Self.close.defaultButton?.id == "close")
        #expect(dialog.hint(for: closeButton) == .return, "Close shows no ⏎ keycap")
    }
}
