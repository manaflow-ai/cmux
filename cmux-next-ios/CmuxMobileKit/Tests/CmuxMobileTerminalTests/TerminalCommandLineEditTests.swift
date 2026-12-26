import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-21: "cmd + backspace on ios doesnt work" (a hardware keyboard). The Mac's terminal
/// (Ghostty's macOS defaults, "natural text editing") sends ⌘⌫ as ^U (delete to the line's start),
/// ⌘← as ^A and ⌘→ as ^E. The phone's terminal sends the same, from a hardware keyboard and from the
/// key row's sticky ⌘.
@Suite struct TerminalCommandLineEditTests {
    /// The control chord a press sends (the key's text with Control and nothing else), or nil.
    static func chord(_ press: TerminalInputRouter.Press) -> String? {
        guard case .handled(let actions) = press, case .key(let event)? = actions.first,
              event.isPress, event.mods == .control else { return nil }
        return event.text
    }

    @Test func hardwareCommandBackspaceIsControlU() {
        var router = TerminalInputRouter()
        let press = router.pressBegan(usage: TerminalHIDUsage.backspace, mods: .command, characters: "\u{7F}",
                                      unmodified: "\u{7F}", at: 100)
        #expect(Self.chord(press) == "u", "⌘⌫ sends ^U, as the Mac's terminal does (got \(press))")
    }

    @Test func hardwareCommandArrowsAreLineStartAndEnd() {
        var router = TerminalInputRouter()
        let left = router.pressBegan(usage: TerminalHIDUsage.left, mods: .command, characters: "", unmodified: "", at: 100)
        #expect(Self.chord(left) == "a", "⌘← sends ^A (got \(left))")
        let right = router.pressBegan(usage: TerminalHIDUsage.right, mods: .command, characters: "", unmodified: "", at: 100)
        #expect(Self.chord(right) == "e", "⌘→ sends ^E (got \(right))")
    }

    /// The release of a ⌘⌫ press is the same chord's release.
    @Test func hardwareCommandBackspaceReleasesItsChord() {
        var router = TerminalInputRouter()
        let press = router.pressBegan(usage: TerminalHIDUsage.backspace, mods: .command, characters: "\u{7F}",
                                      unmodified: "\u{7F}", at: 100)
        guard case .handled(let actions) = press, case .key(let down)? = actions.first else {
            Issue.record("⌘⌫ was left to the text system")
            return
        }
        #expect(router.pressEnded(actions) == [.key(down.released)])
    }

    /// Typed right behind text the text system still holds, ⌘⌫ waits for it, so it clears the whole line.
    @Test func hardwareCommandBackspaceWaitsForTextStillInTheTextSystem() {
        var router = TerminalInputRouter()
        #expect(router.pressBegan(usage: TerminalHIDUsage.usage(forASCII: "x")!, mods: [], characters: "x",
                                  unmodified: "x", at: 100) == .system)
        let press = router.pressBegan(usage: TerminalHIDUsage.backspace, mods: .command, characters: "\u{7F}",
                                      unmodified: "\u{7F}", at: 100)
        #expect(press == .handled([]))
        let sent = router.insertText("x", at: 100)
        #expect(sent.first == .text("x"))
        guard case .key(let event)? = sent.dropFirst().first else {
            Issue.record("⌘⌫ did not follow the text (sent \(sent))")
            return
        }
        #expect(event.mods == .control && event.text == "u")
    }

    /// Other Command keys stay the app's (Copy, Paste, Find, the palette).
    @Test func otherCommandKeysStayWithTheApp() {
        var router = TerminalInputRouter()
        #expect(router.pressBegan(usage: TerminalHIDUsage.usage(forASCII: "c")!, mods: .command, characters: "c",
                                  unmodified: "c", at: 100) == .system)
        #expect(router.pressBegan(usage: TerminalHIDUsage.up, mods: .command, characters: "", unmodified: "", at: 100) == .system)
    }

    /// The key row's ⌘ then its ⌫ (or the software keyboard's delete) is ^U too.
    @Test func stickyCommandBackspaceIsControlU() {
        var router = TerminalInputRouter()
        router.tapSticky(.command, at: 1)
        guard case .key(let event)? = router.key(usage: TerminalHIDUsage.backspace).first else {
            Issue.record("⌘⌫ on the key row sent no key")
            return
        }
        #expect(event.mods == .control)
        #expect(event.text == "u")
        #expect(router.sticky.command == .off)

        router.tapSticky(.command, at: 2)
        guard case .key(let soft)? = router.deleteBackward(at: 3).first else {
            Issue.record("⌘ then the software keyboard's delete sent no key")
            return
        }
        #expect(soft.mods == .control)
        #expect(soft.text == "u")
    }

    /// Option-Backspace (delete a word) is unchanged: Backspace with Alt, which Ghostty sends as ESC DEL.
    @Test func optionBackspaceIsAltBackspace() {
        var router = TerminalInputRouter()
        let press = router.pressBegan(usage: TerminalHIDUsage.backspace, mods: .alternate, characters: "\u{7F}",
                                      unmodified: "\u{7F}", at: 100)
        guard case .handled(let actions) = press, case .key(let event)? = actions.first else {
            Issue.record("⌥⌫ was left to the text system")
            return
        }
        #expect(event.keyCode == TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.backspace))
        #expect(event.mods == .alternate)
    }
}
