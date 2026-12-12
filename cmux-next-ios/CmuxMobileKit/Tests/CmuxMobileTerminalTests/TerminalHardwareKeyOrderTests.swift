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

        /// A plain printable key goes down: the router leaves it to the text system.
        mutating func type(_ text: String) {
            for character in text {
                let key = String(character)
                let usage = TerminalHIDUsage.usage(forASCII: character) ?? 0
                #expect(router.pressBegan(usage: usage, mods: [], characters: key, unmodified: key) == .system)
                inTextSystem.append(key)
            }
        }

        /// A key the router sends itself goes down and comes up.
        mutating func press(_ usage: UInt16, mods: TerminalKeyMods = [], characters: String = "") {
            guard case .handled(let actions) = router.pressBegan(usage: usage, mods: mods, characters: characters,
                                                                unmodified: characters) else {
                Issue.record("the router left a special key to the text system")
                return
            }
            sent += actions
            sent += router.pressEnded(actions)
        }

        /// The text system hands over its next `count` keys (all of them by default).
        mutating func deliverText(_ count: Int? = nil) {
            for _ in 0..<min(count ?? inTextSystem.count, inTextSystem.count) {
                sent += router.insertText(inTextSystem.removeFirst())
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
}
