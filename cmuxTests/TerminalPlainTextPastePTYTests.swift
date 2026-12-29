import AppKit
import CmuxTerminal
import CmuxTerminalCore
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Uses a raw Python receiver, with no shell prompt, Codex, or agent hooks in the data path.
@MainActor
extension TerminalPlainTextPasteStartupTests {
    enum DictationCase: CaseIterable {
        case value, range, queued, interveningText, differentPaste
        case keyBeforeWrite, keyAfterWrite, undoBeforeWrite, socketAfterWrite, queuedPasteKey
    }

    private func dictationRetry(in window: NSWindow) throws -> NSEvent {
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
        ))
        let posted = try #require(key.cgEvent)
        let characters = Array("v".utf16)
        posted.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
        posted.setIntegerValueField(.eventSourceUnixProcessID, value: 1)
        let retry = try #require(NSEvent(cgEvent: posted))
        try #require(retry.charactersIgnoringModifiers == "v")
        try #require(GhosttyNSView.isKeyEventPostedByAnotherProcess(retry))
        return retry
    }

    @Test("Only the original clipboard text can retry a delivered write", arguments: [
        "one\ntwo", "\u{1b}[31mone\ntwo", "one\u{7}\ntwo\u{7f}", "\u{1b}[31mone\ntwo\n", "\u{1b}[31mone"
    ], [true, false])
    func deferredMultilineDelivery(words: String, deliver: Bool) async throws {
        let fixture = try PlainPastePTYFixture(optimized: true)
        defer { fixture.close() }
        try await fixture.waitUntilReady()
        let view = fixture.view
        let key = try dictationRetry(in: fixture.window)
        let before = try #require(view.accessibilityValue() as? String)
        let surface = try #require(TerminalClipboardRequestSurfaceIdentity(terminalSurface: fixture.surface))
        let epoch = fixture.surface.runtimeSurfaceGeneration
        view.terminalClipboardInputSequencer.beginRequest(id: 1, epoch: epoch)
        view.setAccessibilitySelectedText(words)
        try #require(view.accessibilityValue() as? String == before)
        let retry = try #require(view.terminalAccessibilityText.beginInput(paste: key))
        #expect(retry.delivery == nil)
        if deliver {
            view.completeClipboardRead(1, confirmed: false)
        } else {
            view.cancelClipboardRead(1, currentEpoch: epoch, deferredInputDisposition: .discard)
        }
        #expect((retry.delivery?.matches(words, on: surface) == true) == deliver)
        if words != "one\ntwo" {
            #expect(retry.delivery?.matches("one\ntwo", on: surface) != true)
        }
    }

    @Test("Only a matching dictation fallback is redundant", arguments: DictationCase.allCases)
    func dictationPasteAfterUnchangedReadback(_ scenario: DictationCase) async throws {
        let words = "dictated words"
        let clipboard = scenario == .differentPaste ? "other words" : words
        let fixture = try PlainPastePTYFixture(optimized: true, preparedText: clipboard)
        defer { fixture.close() }
        try await fixture.waitUntilReady()
        try #require(fixture.window.makeFirstResponder(fixture.view))
        let retry = try dictationRetry(in: fixture.window)

        // The raw receiver never echoes. A client verifying its AX write
        // immediately sees the old screen and retries with Cmd+V (#21815).
        let generation = fixture.surface.clipboardReadGeneration
        if scenario == .queued {
            fixture.view.paste(nil)
            try #require(fixture.view.hasClipboardInputDeferral)
        }
        // Hold the queue until both inputs have arrived. A key that arrived
        // before the write must not cancel it when the queue drains.
        let bufferedKey = [.keyBeforeWrite, .keyAfterWrite, .undoBeforeWrite, .queuedPasteKey].contains(scenario)
        let physical = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7
        ))
        if bufferedKey {
            fixture.view.terminalClipboardInputSequencer.beginRequest(
                id: 1, epoch: fixture.surface.runtimeSurfaceGeneration
            )
            if scenario == .keyBeforeWrite { fixture.view.keyDown(with: physical) }
            if scenario == .undoBeforeWrite {
                // Replay the same binding that an unbound Cmd+Z invokes at a prompt.
                let queued = fixture.view.deferRuntimeInputDuringClipboardRead(estimatedBytes: 1) {
                    _ = fixture.view.performBindingAction(TerminalLineEditorUndo.bindingAction)
                }
                try #require(queued)
            }
        }
        func readback() -> String? {
            if scenario == .range {
                let count = fixture.view.accessibilityNumberOfCharacters()
                return fixture.view.accessibilityString(for: NSRange(location: 0, length: count))
            }
            return fixture.view.accessibilityValue() as? String
        }
        let before = try #require(readback())
        fixture.view.setAccessibilitySelectedText(words)
        try #require(readback() == before)
        if scenario == .keyAfterWrite { fixture.view.keyDown(with: physical) }
        if scenario == .keyBeforeWrite || scenario == .undoBeforeWrite {
            fixture.view.completeClipboardRead(1, confirmed: false)
        }
        if scenario == .interveningText { fixture.view.insertText(" / ") }
        if scenario == .socketAfterWrite { try #require(fixture.surface.sendInputResult(" / ") == .sent) }
        if scenario == .range {
            try #require(fixture.view.performKeyEquivalent(with: retry))
        } else if scenario == .queuedPasteKey {
            // A binding that the menu cannot claim runs through keyDown.
            fixture.view.keyDown(with: retry)
        } else {
            try #require(fixture.view.performKeyEquivalentAfterMenuMiss(with: retry))
        }

        // The first bracketed paste ends the receipt. A separator before an
        // intentional repeat distinguishes it from the earlier fallback.
        if scenario == .keyAfterWrite || scenario == .queuedPasteKey {
            fixture.view.completeClipboardRead(1, confirmed: false)
        }
        let expectsRetry = ![.interveningText, .differentPaste, .keyAfterWrite, .socketAfterWrite].contains(scenario)
        if expectsRetry {
            fixture.view.insertText(" / ")
            fixture.view.paste(nil)
        }
        let priorPastes = scenario == .queued ? 1 : 0
        let receipt = try await fixture.receipt(trial: priorPastes)
        let bytes = try #require(receipt["hex"] as? String)
        let prefix = scenario == .keyBeforeWrite ? "x" : (scenario == .undoBeforeWrite ? "\u{1f}" : "")
        let separator = scenario == .differentPaste ? "" : (scenario == .keyAfterWrite ? "x" : " / ")
        let expected = prefix + words + separator + "\u{1b}[200~" + clipboard + "\u{1b}[201~"
        #expect(bytes == expected.utf8.map { String($0, radix: 16).leftPaddedByte }.joined())
        #expect(fixture.surface.clipboardReadGeneration == generation + priorPastes + (expectsRetry ? 2 : 1))
    }

    @Test("The next paste follows normalized dictation and its Return without a duplicate")
    func normalizedDictationPaste() async throws {
        let raw = "\u{1b}[31mone\u{7}\ntwo\n"
        let fixture = try PlainPastePTYFixture(optimized: true, preparedText: raw)
        defer { fixture.close() }
        try await fixture.waitUntilReady()
        let view = fixture.view
        try #require(fixture.window.makeFirstResponder(view))
        let retry = try dictationRetry(in: fixture.window)
        let generation = fixture.surface.clipboardReadGeneration
        let before = try #require(view.accessibilityValue() as? String)
        view.setAccessibilitySelectedText(raw)
        try #require(view.accessibilityValue() as? String == before)
        try #require(view.performKeyEquivalentAfterMenuMiss(with: retry))

        // A second block ends the receiver's next record. A duplicate would
        // end it early, before the marker arrives.
        view.setAccessibilitySelectedText("next\nblock")
        let blocks = ["\u{1b}[200~one\ntwo\u{1b}[201~", "\r\u{1b}[200~next\nblock\u{1b}[201~"]
        for (trial, expected) in blocks.enumerated() {
            let receipt = try await fixture.receipt(trial: trial)
            let bytes = try #require(receipt["hex"] as? String)
            #expect(bytes == expected.utf8.map { String($0, radix: 16).leftPaddedByte }.joined())
        }
        #expect(fixture.surface.clipboardReadGeneration == generation + 1)
    }

    @Test("Dictation paste retains requested text after the sender restores the clipboard")
    func clipboardRestorationAfterNativePaste() async throws {
        defer { NSPasteboard.general.clearContents() }
        // Model the measured 271 ms fresh helper startup, beyond the sender's
        // 100 ms restore window. Delaying startup must not delay an accepted paste.
        let fixture = try PlainPastePTYFixture(optimized: true, workerStartupDelay: 0.3)
        defer { fixture.close() }
        try await fixture.waitUntilReady()
        // Dictation needs the prewarmed reader at its request wait; a fixed
        // 600 ms sleep lost that race to a slow wrapper launch on a loaded runner.
        try await fixture.waitUntilStandbyReaderServes()
        let savedText = "previous clipboard contents"
        for trial in 0..<3 {
            let transcription = "dictation-\(trial) 日本語 🦀\nsecond line\n"
            NSPasteboard.general.clearContents()
            try #require(NSPasteboard.general.setString(transcription, forType: .string))
            switch trial {
            case 0:
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: fixture.window.windowNumber, context: nil,
                    characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
                ))
                // On a live window server the fixture window is not key, and
                // cmux's focus handling yields the terminal's responder to the
                // window during the wait above. A real Cmd+V arrives through the
                // key window with the terminal as first responder, so restore
                // that precondition, as realPTYDelivery does.
                try #require(fixture.window.makeFirstResponder(fixture.view))
                try #require(
                    fixture.view.performKeyEquivalent(with: event),
                    "Cmd+V was not handled; firstResponder=\(String(describing: fixture.window.firstResponder))"
                )
            case 1:
                fixture.view.paste(nil)
            default:
                try #require(fixture.view.performBindingAction("paste_from_clipboard"))
            }
            let restoration = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(100))
                NSPasteboard.general.clearContents()
                try #require(NSPasteboard.general.setString(savedText, forType: .string))
            }
            defer { restoration.cancel() }
            let receipt = try await fixture.receipt(trial: trial)
            try await restoration.value
            let bytes = try #require(receipt["hex"] as? String)
            let expected = Data(("\u{1b}[200~" + transcription + "\u{1b}[201~").utf8)
            #expect(bytes == expected.map { String($0, radix: 16).leftPaddedByte }.joined())
            #expect(NSPasteboard.general.string(forType: .string) == savedText)
        }
        let launches = try String(contentsOf: fixture.launches, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(launches == ["text"])
    }

    @Test("Cold and repeated keyboard, menu and runtime pastes preserve PTY bytes")
    func realPTYDelivery() async throws {
        defer { NSPasteboard.general.clearContents() }
        for optimized in [false, true] {
            let fixture = try PlainPastePTYFixture(optimized: optimized)
            defer { fixture.close() }
            try await fixture.waitUntilReady()
            try await fixture.warmWorkerLaunchPath()
            for trial in 0..<6 {
                let text = "paste-\(trial) 日本語 🦀 e\u{301}\nsecond\tline\n"
                NSPasteboard.general.clearContents()
                try #require(NSPasteboard.general.setString(text, forType: .string))
                let started = Date().timeIntervalSince1970
                switch trial % 3 {
                case 0:
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: fixture.window.windowNumber, context: nil,
                        characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
                    ))
                    // A real Cmd+V reaches the terminal through its key window,
                    // where the terminal is first responder. On a live window
                    // server (the owned Mac runners) this fixture window is not
                    // key, and cmux's focus handling has yielded the terminal's
                    // responder to the window by the time the key is sent.
                    // Restore the key-window precondition per keystroke.
                    try #require(fixture.window.makeFirstResponder(fixture.view))
                    try #require(
                        fixture.view.performKeyEquivalent(with: event),
                        "Cmd+V was not handled; firstResponder=\(String(describing: fixture.window.firstResponder))"
                    )
                case 1:
                    fixture.view.paste(nil)
                default:
                    try #require(fixture.view.performBindingAction("paste_from_clipboard"))
                }
                let receipt = try await fixture.receipt(trial: trial)
                let bytes = try #require(receipt["hex"] as? String)
                let expected = Data(("\u{1b}[200~" + text + "\u{1b}[201~").utf8)
                #expect(bytes == expected.map { String($0, radix: 16).leftPaddedByte }.joined())
                let received = try #require(receipt["received_at"] as? Double)
                print("PASTE_PTY optimized=\(optimized) trial=\(trial) entry=\(trial % 3) duration_ms=\((received - started) * 1000) bytes=\(expected.count)")
            }
            let launches = try String(contentsOf: fixture.launches, encoding: .utf8)
                .split(separator: "\n").map(String.init)
            #expect(launches == Array(repeating: optimized ? "text" : "full", count: 6))
            print("PASTE_SPAWNS optimized=\(optimized) full=\(launches.filter { $0 == "full" }.count) text=\(launches.filter { $0 == "text" }.count)")
        }
    }
}

private extension String {
    var leftPaddedByte: String { count == 1 ? "0" + self : self }
}
