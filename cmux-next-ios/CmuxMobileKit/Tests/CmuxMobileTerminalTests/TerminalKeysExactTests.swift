#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Every key the phone takes reaches the send path once, in order, as the
/// bytes the Mac should get (Leo, 2026-11-29: "THE TERMINAL THING" / "THE
/// TYPING THE BEHAVIOUR ETC"). A real Ghostty mirror surface in a window is
/// driven through its `UITextInput` and key-row entry points, the calls the
/// software keyboard, input methods, dictation, text replacement and the key
/// row make; `onInput` is what the session hands the link. The link below it
/// is checked by cmux-wg's `keystrokes_exact.rs`.
@MainActor
@Suite(.serialized) struct TerminalKeysExactTests {
    @MainActor final class Sink { var sent = Data() }

    private func surface() throws -> (TerminalSurfaceView, Sink, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        window.isHidden = false
        window.addSubview(surface)
        let sink = Sink()
        surface.onInput = { [sink] data in sink.sent.append(data) }
        try #require(surface.surface != nil)
        return (surface, sink, window)
    }

    /// Runs `step`, waits up to 1 s for `expected` more bytes, and checks them.
    private func expect(_ sink: Sink, _ expected: String, _ label: String,
                        _ step: () -> Void) async {
        let start = sink.sent.count
        step()
        let want = Data(expected.utf8)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while sink.sent.count < start + want.count, ContinuousClock.now < deadline { await Task.yield() }
        // A little longer, so a duplicate shows up as extra bytes.
        for _ in 0..<20 { await Task.yield() }
        let got = sink.sent.subdata(in: start..<sink.sent.count)
        #expect(got == want, "\(label): sent \(Array(got)) want \(Array(want))")
    }

    @Test func mixedTypingReachesTheSendPathExactly() async throws {
        let (view, sink, window) = try surface()
        _ = window
        await expect(sink, "ls", "typing") { view.insertText("l"); view.insertText("s") }
        await expect(sink, "\u{7f}", "delete") { view.deleteBackward() }
        await expect(sink, " -la", "space then word") { for key in [" ", "-", "l", "a"] { view.insertText(key) } }
        // Pinyin: composed, drawn only, then committed by unmarkText.
        await expect(sink, "你", "marked then unmark") {
            view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
            view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
            view.setMarkedText("你", selectedRange: NSRange(location: 1, length: 0))
            view.unmarkText()
        }
        // An input method that commits by inserting its candidate.
        await expect(sink, "好", "marked then insert") {
            view.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0))
            view.insertText("好")
        }
        #expect(view.input.markedText == nil)
        // Backspace inside a composition edits it and sends nothing.
        await expect(sink, "", "delete inside composition") {
            view.setMarkedText("ab", selectedRange: NSRange(location: 2, length: 0))
            view.deleteBackward()
            view.deleteBackward()
        }
        #expect(view.input.markedText == nil)
        // Text replacement and suggestions replace a range of the virtual document.
        await expect(sink, "omw ", "replacement") {
            view.replace(TerminalTextRange(start: 0, end: 1), withText: "omw ")
        }
        await expect(sink, "", "empty replacement") {
            view.replace(TerminalTextRange(start: 0, end: 1), withText: "")
        }
        // Dictation arrives as one insert.
        await expect(sink, "git status", "dictation") { view.insertText("git status") }
        // A 200-key burst, as fast as the main thread runs.
        let burst = String((0..<200).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
        await expect(sink, burst, "200-key burst") { for key in burst { view.insertText(String(key)) } }
        // The key row: arrows, Tab, ^C, and the keyboard's Return.
        await expect(sink, "\u{1b}[A\t\u{3}\r", "key row and Return") {
            view.perform(view.input.key(usage: TerminalHIDUsage.up))
            view.perform(view.input.key(usage: TerminalHIDUsage.tab))
            view.perform(view.input.control("c"))
            view.insertText("\n")
        }
        // A sticky ⌃ armed on the key row applies to the next software key only.
        await expect(sink, "\u{4}d", "sticky control") {
            view.input.tapSticky(.control, at: 1)
            view.insertText("d")
            view.insertText("d")
        }
        // Paste goes as one block.
        await expect(sink, "echo hi", "paste") { view.perform([.paste("echo hi")]) }
    }

    /// A commit that inserts its candidate clears the composition it replaced:
    /// otherwise the old letters stay drawn at the cursor over the new ones.
    @Test func insertingOverMarkedTextClearsThePreedit() {
        var router = TerminalInputRouter()
        _ = router.setMarkedText("hao")
        #expect(router.insertText("好") == [.preedit(""), .text("好")])
        #expect(router.insertText("x") == [.text("x")])
    }
}
#endif
