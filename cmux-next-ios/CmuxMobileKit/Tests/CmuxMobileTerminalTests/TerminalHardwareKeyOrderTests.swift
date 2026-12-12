import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Keystroke order on a hardware keyboard: what reaches Ghostty is in the order the keys went
/// down. A plain printable key goes to UIKit's text system (KB2), which hands its text back
/// through `insertText` later, behind its own queue; Return, Esc, Tab and Ctrl/Alt chords are
/// sent from `pressesBegan`. On the fleet rig, 41 characters in 0.32 s followed at once by
/// Return ran `echo abcdefghijklmnopq` and left `rstuvwxyz0123456789` on the next line, 4 times
/// of 4 (2026-12-11): Return was sent while the text system still held the last 19 characters.
///
/// These tests play UIKit's part: `pressBegan` for every key in the order pressed, and
/// `insertText` for the printable ones when the text system gets to them.
@Suite struct TerminalHardwareKeyOrderTests {
    static let burst = "echo abcdefghijklmnopqrstuvwxyz0123456789"

    /// A hardware keyboard as UIKit delivers it: presses at once, their text later.
    struct Keyboard {
        var router = TerminalInputRouter()
        /// What went to Ghostty, in order.
        var sent: [TerminalInputAction] = []
        /// Text the text system has not handed to `insertText` yet.
        var inTextSystem: [String] = []
        /// One instant for every step: nothing here depends on how fast the test runs.
        let now: TimeInterval = 100

        /// A plain printable key goes down: the router leaves it to the text system.
        mutating func type(_ text: String) {
            for character in text {
                let key = String(character)
                let usage = TerminalHIDUsage.usage(forASCII: character) ?? 0
                #expect(router.pressBegan(usage: usage, mods: [], characters: key, unmodified: key, at: now) == .system)
                inTextSystem.append(key)
            }
        }

        /// A key the router sends itself goes down and comes up.
        mutating func press(_ usage: UInt16, mods: TerminalKeyMods = [], characters: String = "") {
            guard case .handled(let actions) = router.pressBegan(usage: usage, mods: mods, characters: characters,
                                                                unmodified: characters, at: now) else {
                Issue.record("the router left a special key to the text system")
                return
            }
            sent += actions
            sent += router.pressEnded(actions)
        }

        /// An arrow, as the view sends it: UIKit's key command, never `pressBegan`
        /// (`navigationKey`), through `inOrder`.
        mutating func arrow(_ usage: UInt16) {
            let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage))
            sent += router.inOrder([.key(event), .key(event.released)], at: now)
        }

        /// The text system hands over its next `count` keys (all of them by default).
        mutating func deliverText(_ count: Int? = nil) {
            for _ in 0..<min(count ?? inTextSystem.count, inTextSystem.count) {
                sent += router.insertText(inTextSystem.removeFirst(), at: now)
            }
        }

        /// What the shell reads: text as typed, Return as CR, Esc as ESC, Ctrl-C as ^C.
        var typed: String {
            sent.reduce(into: "") { line, action in
                switch action {
                case .text(let text): line += text
                case .key(let event) where event.isPress:
                    if event.keyCode == TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.enter) { line += "\r" }
                    else if event.keyCode == TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.escape) { line += "\u{1B}" }
                    else if event.mods.contains(.control), event.text == "c" { line += "\u{03}" }
                    else if event.keyCode == TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.left) { line += "<left>" }
                    else { line += "<key \(event.keyCode)>" }
                default: break
                }
            }
        }
    }

    @Test func returnRightAfterABurstArrivesAfterTheWholeBurst() {
        var keyboard = Keyboard()
        keyboard.type(Self.burst)
        // Return goes down before the text system handed over a single character.
        keyboard.press(TerminalHIDUsage.enter)
        keyboard.deliverText()
        #expect(keyboard.typed == Self.burst + "\r")
    }

    /// The rig's split: 22 characters delivered, 19 still in the text system when Return went down.
    @Test func returnWaitsForTheCharactersTheTextSystemStillHolds() {
        var keyboard = Keyboard()
        keyboard.type(Self.burst)
        keyboard.deliverText(22)
        keyboard.press(TerminalHIDUsage.enter)
        keyboard.deliverText()
        #expect(keyboard.typed == Self.burst + "\r")
    }

    /// Esc after a burst in vim's insert mode, and Ctrl-C after a typed line: the same class.
    @Test func escapeAndControlChordsKeepTheirPlaceToo() {
        var keyboard = Keyboard()
        keyboard.type("ihello")
        keyboard.press(TerminalHIDUsage.escape)
        keyboard.deliverText()
        #expect(keyboard.typed == "ihello\u{1B}")

        keyboard = Keyboard()
        keyboard.type("sleep 9")
        keyboard.press(TerminalHIDUsage.usage(forASCII: "c") ?? 0, mods: .control, characters: "c")
        keyboard.deliverText()
        #expect(keyboard.typed == "sleep 9\u{03}")
    }

    /// The rig's control run (a 3 s pause before Return): nothing is waiting, so Return goes at once.
    @Test func returnGoesAtOnceWhenTheTextSystemHoldsNothing() {
        var keyboard = Keyboard()
        keyboard.type(Self.burst)
        keyboard.deliverText()
        keyboard.press(TerminalHIDUsage.enter)
        #expect(keyboard.typed == Self.burst + "\r")
        // And with nothing typed before it.
        keyboard = Keyboard()
        keyboard.press(TerminalHIDUsage.enter)
        #expect(keyboard.typed == "\r")
    }

    // MARK: The wait's edges (times in seconds, given by hand)

    static let enter = TerminalHIDUsage.enter

    /// A held press comes with its release, in order behind the text; `pressEnded` adds none.
    @Test func aHeldPressGoesOutWithItsReleaseOnce() {
        var router = TerminalInputRouter()
        #expect(router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 10) == .system)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "\r", unmodified: "\r", at: 10.01) == .handled([]))
        #expect(router.pressEnded([]).isEmpty)
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(Self.enter))
        #expect(router.insertText("a", at: 10.1) == [.text("a"), .key(event), .key(event.released)])
        #expect(router.releasedHeldKeys)
        #expect(router.heldKeysDeadline == nil)
        // Nothing is left: the next text is text alone.
        #expect(router.insertText("b", at: 10.2) == [.text("b")])
        #expect(!router.releasedHeldKeys)
    }

    /// A key the text system never hands back (it swallowed it) holds Return for
    /// `textSystemWait` and no longer; a key that old holds nothing.
    @Test func aKeyTheTextSystemSwallowedHoldsReturnOnlyForTheWait() {
        var router = TerminalInputRouter()
        let wait = TerminalInputRouter.textSystemWait
        _ = router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 10)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10.2) == .handled([]))
        #expect(router.heldKeysDeadline == 10 + wait)
        #expect(router.releaseOverdueKeys(at: 10 + wait - 0.01).isEmpty)
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(Self.enter))
        #expect(router.releaseOverdueKeys(at: 10 + wait) == [.key(event), .key(event.released)])
        #expect(router.heldKeysDeadline == nil)
        // Given up on: Return is immediate again, and so it is long after a swallowed key.
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10 + wait + 0.1) == .handled([.key(event)]))
        _ = router.pressBegan(usage: 0x05, mods: [], characters: "b", unmodified: "b", at: 20)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 20 + wait) == .handled([.key(event)]))
    }

    /// A slow text system that keeps delivering is never overtaken: each key it hands back
    /// restarts the wait.
    @Test func everyDeliveredKeyRestartsTheWait() {
        var router = TerminalInputRouter()
        let wait = TerminalInputRouter.textSystemWait
        for (index, character) in "abc".enumerated() {
            _ = router.pressBegan(usage: UInt16(0x04 + index), mods: [], characters: String(character),
                                  unmodified: String(character), at: 10)
        }
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10) == .handled([]))
        #expect(router.insertText("a", at: 10 + wait * 0.9) == [.text("a")])
        #expect(router.releaseOverdueKeys(at: 10 + wait * 1.5).isEmpty)
        #expect(router.insertText("b", at: 10 + wait * 1.6) == [.text("b")])
        #expect(router.insertText("c", at: 10 + wait * 2.4).count == 3)
    }

    /// Backspace is the text system's too (`deleteBackward`): Return waits for it as for text.
    @Test func returnWaitsBehindABackspaceTheTextSystemHolds() {
        var router = TerminalInputRouter()
        _ = router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 10)
        #expect(router.pressBegan(usage: TerminalHIDUsage.backspace, mods: [], characters: "", unmodified: "", at: 10) == .system)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10) == .handled([]))
        #expect(router.insertText("a", at: 10.1) == [.text("a")])
        let backspace = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.backspace))
        let enter = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(Self.enter))
        #expect(router.deleteBackward(at: 10.2) == [.key(backspace), .key(backspace.released), .key(enter), .key(enter.released)])
    }

    /// Two held keys keep their own order, and a key behind a held one waits too.
    @Test func heldKeysKeepTheirOwnOrder() {
        var keyboard = Keyboard()
        keyboard.type("ls")
        keyboard.press(TerminalHIDUsage.enter)
        keyboard.press(TerminalHIDUsage.escape)
        keyboard.deliverText()
        #expect(keyboard.typed == "ls\r\u{1B}")
    }

    /// An arrow (a key command) and a hardware paste take their place through `inOrder`.
    @Test func keyCommandsAndPastesTakeTheirPlace() {
        var router = TerminalInputRouter()
        let up = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.up))
        #expect(router.inOrder([.key(up), .key(up.released)], at: 5) == [.key(up), .key(up.released)])
        _ = router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 10)
        #expect(router.inOrder([.key(up), .key(up.released)], at: 10).isEmpty)
        #expect(router.inOrder([.paste("x")], at: 10).isEmpty)
        #expect(router.insertText("a", at: 10.1) == [.text("a"), .key(up), .key(up.released), .paste("x")])
    }

    /// Keys that type nothing (Shift alone), app commands (⌘) and an input method's keys are
    /// never waited for; a key that became marked text releases what waited behind it.
    @Test func keysThatHandNoTextBackHoldNothing() {
        var router = TerminalInputRouter()
        let enter = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(Self.enter))
        #expect(router.pressBegan(usage: 0xE1, mods: .shift, characters: "", unmodified: "", at: 10) == .system)
        #expect(router.pressBegan(usage: 0x0E, mods: .command, characters: "k", unmodified: "k", at: 10) == .system)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10) == .handled([.key(enter)]))

        _ = router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 20)
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 20) == .handled([]))
        #expect(router.setMarkedText("a") == [.key(enter), .key(enter.released), .preedit("a")])
        #expect(router.heldKeysDeadline == nil)
    }

    /// A held key repeats through the text system with no press of its own, and the software
    /// keyboard types with none at all: text nobody waited for changes nothing.
    @Test func textNobodyWaitedForIsJustText() {
        var router = TerminalInputRouter()
        #expect(router.insertText("a", at: 10) == [.text("a")])
        #expect(router.insertText("a", at: 10.05) == [.text("a")])
        let enter = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(Self.enter))
        #expect(router.pressBegan(usage: Self.enter, mods: [], characters: "", unmodified: "", at: 10.06) == .handled([.key(enter)]))
    }

    // MARK: Arrows (key commands)

    /// A lone arrow is sent at once, press and release, and nothing stays held.
    @Test func aLoneArrowIsSentAtOnce() {
        var keyboard = Keyboard()
        keyboard.arrow(TerminalHIDUsage.left)
        let left = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.left))
        #expect(keyboard.sent == [.key(left), .key(left.released)])
        #expect(keyboard.router.heldKeysDeadline == nil)
    }

    /// `echo ab`, Left, Left, `X`, Return with a pause between steps (the text system has
    /// handed everything over before each arrow): each arrow goes at once, in its place.
    @Test func arrowsAfterDeliveredTextGoAtOnceInTheirPlace() {
        var keyboard = Keyboard()
        keyboard.type("echo ab")
        keyboard.deliverText()
        keyboard.arrow(TerminalHIDUsage.left)
        #expect(keyboard.typed == "echo ab<left>")
        keyboard.arrow(TerminalHIDUsage.left)
        #expect(keyboard.typed == "echo ab<left><left>")
        keyboard.type("X")
        keyboard.deliverText()
        keyboard.press(TerminalHIDUsage.enter)
        #expect(keyboard.typed == "echo ab<left><left>X\r")
        #expect(keyboard.router.heldKeysDeadline == nil)
    }

    /// The same without pauses: the arrows wait for the text before them, and the `X` typed
    /// after them still comes after them.
    @Test func arrowsRightAfterABurstKeepTheirPlace() {
        var keyboard = Keyboard()
        keyboard.type("echo ab")
        keyboard.arrow(TerminalHIDUsage.left)
        keyboard.arrow(TerminalHIDUsage.left)
        #expect(keyboard.sent.isEmpty)
        keyboard.deliverText()
        keyboard.type("X")
        keyboard.deliverText()
        keyboard.press(TerminalHIDUsage.enter)
        #expect(keyboard.typed == "echo ab<left><left>X\r")
    }

    /// An arrow held behind text the text system never hands over is not lost: it goes out
    /// when the wait ends.
    @Test func aHeldArrowIsNeverDropped() {
        var router = TerminalInputRouter()
        let left = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(TerminalHIDUsage.left))
        _ = router.pressBegan(usage: 0x04, mods: [], characters: "a", unmodified: "a", at: 10)
        #expect(router.inOrder([.key(left), .key(left.released)], at: 10.1).isEmpty)
        #expect(router.releaseOverdueKeys(at: 10 + TerminalInputRouter.textSystemWait) == [.key(left), .key(left.released)])
    }
}
