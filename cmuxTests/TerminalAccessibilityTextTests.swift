import AppKit
import CmuxTerminal
import CmuxTerminalCore
import Foundation
import GhosttyKit
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
@Suite("Terminal accessibility text")
struct TerminalAccessibilityTextTests {
    private let screen = "~/src main\n$ echo ready\nready\n$ "
    private let testNow: TimeInterval = 100

    /// Vends each value to a fresh model the way AX reads do, a snapshot apart.
    private func model(vending values: [String]) -> TerminalAccessibilityText {
        let text = TerminalAccessibilityText()
        for (offset, value) in values.enumerated() {
            _ = text.value(now: testNow + Double(offset), read: { value })
        }
        return text
    }

    @Test("A value that splices text into what the client read inserts only that text")
    func splicedValueYieldsTheInsertion() {
        let text = model(vending: [screen])
        #expect(text.insertedText(settingValue: screen + "git status", now: testNow) == "git status")
        #expect(text.insertedText(settingValue: "git status" + screen, now: testNow) == "git status")
        let middle = screen.index(screen.startIndex, offsetBy: 11)
        var spliced = screen
        spliced.insert(contentsOf: "hello ", at: middle)
        #expect(text.insertedText(settingValue: spliced, now: testNow) == "hello ")
    }

    @Test("A value spliced into an older read still inserts only the text after the screen changed")
    func staleReadStillYieldsTheInsertion() {
        let older = screen
        let newer = "ready\n$ \nagent output line one\nagent output line two\n"
        let text = model(vending: [older, newer])
        #expect(text.insertedText(settingValue: older + "git status", now: testNow) == "git status")
    }

    @Test("An exact older read wins over a newer screen that shares most of its text")
    func exactOlderReadBeatsPartialNewerMatch() {
        let history = (1...40).map { "build step \($0) done\n" }.joined()
        let older = history + "$ "
        let newer = history + "warning: cache miss\n$ "
        let text = model(vending: [older, newer])
        #expect(text.insertedText(settingValue: older + "git status", now: testNow + 1) == "git status")
    }

    @Test("A delayed edit survives more than eight newer screen reads")
    func delayedReadSurvivesScreenChurn() {
        let newerScreens = (1...10).map { "new screen \($0)\n$ " }
        let text = model(vending: [screen] + newerScreens)
        #expect(text.insertedText(settingValue: screen + "git status", now: testNow + 10) == "git status")
    }

    @Test("A vended value expires after the edit window")
    func expiredReadIsLiteral() {
        let text = model(vending: [screen])
        let expiredAt = testNow + TerminalAccessibilityText.vendedValueHistoryLifetime
        #expect(text.insertedText(settingValue: screen + "git status", now: expiredAt) == screen + "git status")
    }

    @Test("A cached AX read renews the edit window without rereading the screen")
    func cachedReadRenewsEditWindow() {
        let text = model(vending: [screen])
        #expect(text.value(now: testNow + 0.25, read: { "unexpected fresh screen" }) == screen)
        _ = text.value(now: testNow + 1, read: { "newer screen\n$ " })
        let originalExpiry = testNow + TerminalAccessibilityText.vendedValueHistoryLifetime
        #expect(text.insertedText(settingValue: screen + "git status", now: originalExpiry) == "git status")
        #expect(text.insertedText(settingValue: screen + "git status", now: originalExpiry + 0.25) == screen + "git status")
    }

    @Test("The UTF-8 byte budget evicts the least recently vended value first")
    func byteBudgetEvictsLeastRecentlyVendedValue() {
        let byteLimit = TerminalAccessibilityText.vendedValueHistoryByteLimit
        let older = String(repeating: "a", count: byteLimit / 2)
        let newer = String(repeating: "😀", count: byteLimit / 8)
        let text = model(vending: [older, newer, older, "last"])
        #expect(text.vendedValues == [older, "last"])
        #expect(text.vendedValues.reduce(0) { $0 + $1.utf8.count } <= byteLimit)
    }

    @Test("A value larger than the history budget does not evict retained reads")
    func oversizedValueIsNotRetained() {
        let oversized = String(repeating: "a", count: TerminalAccessibilityText.vendedValueHistoryByteLimit + 1)
        let text = model(vending: [screen, oversized])
        #expect(text.vendedValues == [screen])
        #expect(text.insertedText(settingValue: screen + "git status", now: testNow + 1) == "git status")
    }

    @Test("A value that doesn't keep the text the client read is inserted as is")
    func unrelatedValueIsLiteral() {
        #expect(model(vending: [screen]).insertedText(settingValue: "hello world", now: testNow) == "hello world")
        #expect(model(vending: []).insertedText(settingValue: "$ ", now: testNow) == "$ ")
        #expect(model(vending: [screen]).insertedText(settingValue: "ends with a space ", now: testNow) == "ends with a space ")
        #expect(model(vending: ["% "]).insertedText(settingValue: "hello ", now: testNow) == "hello ")
    }

    @Test("Setting the value the client read inserts nothing")
    func unchangedValueInsertsNothing() {
        #expect(model(vending: [screen]).insertedText(settingValue: screen, now: testNow) == "")
    }

    @Test("Trailing line breaks split off as a submit")
    func trailingLineBreaksSplit() {
        for (text, body, lineBreaks) in [("one\ntwo\r\n", "one\ntwo", "\r\n"), ("one line", "one line", ""), ("\n", "", "\n")] {
            let split = TerminalAccessibilityText.splitTrailingLineBreaks(text)
            #expect(split.body == body)
            #expect(split.lineBreaks == lineBreaks)
        }
    }

    @Test("Paste payload keeps text, tabs and line breaks but drops other control characters")
    func pastePayloadDropsControls() {
        #expect(TerminalAccessibilityText.pastePayload("a\tb\nc\u{1b}[201~d\u{7f}\u{9b}e") == "a\tb\nc[201~de")
    }

    @Test("Snapshot answers repeated queries until it expires or is invalidated")
    func snapshotCaching() {
        let text = TerminalAccessibilityText()
        var reads = 0
        let read: () -> String? = {
            reads += 1
            return "read \(reads)"
        }
        #expect(text.value(now: 10, read: read) == "read 1")
        #expect(text.value(now: 10.2, read: read) == "read 1")
        #expect(text.value(now: 10 + TerminalAccessibilityText.snapshotLifetime, read: read) == "read 2")
        text.invalidate()
        #expect(text.value(now: 10.6, read: read) == "read 3")
        #expect(text.vendedValues == ["read 1", "read 2", "read 3"])
    }

    private let surface = TerminalClipboardRequestSurfaceIdentity(surfaceAddress: 1, generation: 2)

    private func pasteKey(
        sourcePID: Int64,
        flags: CGEventFlags = .maskCommand,
        keyCode: CGKeyCode = 9,
        timestamp: TimeInterval
    ) throws -> NSEvent {
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        // A synthetic event that never goes through the event queue starts at zero.
        key.timestamp = CGEventTimestamp(timestamp * 1_000_000_000)
        key.flags = flags
        let characters = Array("v".utf16)
        key.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
        key.setIntegerValueField(.eventSourceUnixProcessID, value: sourcePID)
        let event = try #require(NSEvent(cgEvent: key))
        try #require(event.charactersIgnoringModifiers == "v")
        return event
    }

    @Test("The paste fixture posts V from the ABC and Dvorak key positions", arguments: [9, 47] as [CGKeyCode])
    func pasteKeyLayout(keyCode: CGKeyCode) throws {
        let text = model(vending: [screen])
        text.insert("words", on: surface, for: NSView(), now: testNow, send: { $0?.accept("words") })
        _ = text.value(now: testNow + 0.01) { screen }
        let event = try pasteKey(sourcePID: 1, keyCode: keyCode, timestamp: testNow + 0.02)
        let retry = try #require(text.beginInput(paste: event, now: testNow + 0.03))
        #expect(retry.delivery?.matches("words", on: surface) == true)
    }

    @Test("A rendered echo preserves an already posted retry until the client reads the change", arguments: [false, true])
    func echoAfterUnchangedReadback(confirmEcho: Bool) throws {
        let text = model(vending: [screen])
        let view = NSView()
        var completions = 0
        text.insert("words", on: surface, for: view, now: testNow, send: { $0?.accept("words") }) {
            completions += 1
        }
        let readback = text.value(now: testNow + 0.01) { screen }
        #expect(readback == screen)
        #expect(text.vendedValues == [screen])

        let retry = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        #expect(text.screenDidChange { screen + "words" })
        #expect(!text.screenDidChange { screen + "more" })
        #expect(completions == 1)
        if confirmEcho {
            #expect(text.value(now: testNow + 0.03) { screen + "words" } == screen + "words")
        }
        let delivery = text.beginInput(paste: retry, now: testNow + 0.04)?.delivery
        #expect((delivery?.matches("words", on: surface) == true) == !confirmEcho)
        #expect(text.beginInput(paste: retry, now: testNow + 0.05) == nil)
    }

    @Test("A paste needs a complete write, an unchanged AX readback and an injected Cmd+V")
    func intentionalPastesStillPass() throws {
        let retry = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        let view = NSView()
        func attempt(accepted: String?, readback: String?, event: NSEvent?) -> TerminalAccessibilityText.Delivery? {
            let text = model(vending: [screen])
            text.insert("words", on: surface, for: view, now: testNow, send: { write in
                if let accepted { write?.accept(accepted) }
            })
            if let readback { _ = text.value(now: testNow + 0.01) { readback } }
            return text.beginInput(paste: event, now: testNow + 0.03)?.delivery
        }
        #expect(attempt(accepted: "words", readback: screen, event: retry)?.matches("words", on: surface) == true)
        #expect(attempt(accepted: nil, readback: screen, event: retry) == nil)
        #expect(attempt(accepted: "word", readback: screen, event: retry) == nil)
        #expect(attempt(accepted: "other", readback: screen, event: retry) == nil)
        #expect(attempt(accepted: "words", readback: nil, event: retry) == nil)
        #expect(attempt(accepted: "words", readback: screen + "words", event: retry) == nil)
        #expect(attempt(accepted: "words", readback: screen, event: nil) == nil)
        let hardware = try pasteKey(sourcePID: 0, timestamp: testNow + 0.02)
        #expect(attempt(accepted: "words", readback: screen, event: hardware) == nil)
        let plain = try pasteKey(sourcePID: 1, flags: [.maskCommand, .maskShift], timestamp: testNow + 0.02)
        #expect(attempt(accepted: "words", readback: screen, event: plain) == nil)
    }

    @Test("A queued fallback waits for the whole insertion, including a trailing Return")
    func queuedInsertionNeedsAllParts() throws {
        let text = model(vending: [screen])
        var deferred: TerminalAccessibilityText.Insertion?
        text.insert("one\ntwo\n", on: surface, for: NSView(), now: testNow, send: { deferred = $0 })
        let insertion = try #require(deferred)
        _ = text.value(now: testNow + 0.01) { screen }
        let retry = try pasteKey(sourcePID: 1, timestamp: testNow + 0.25)
        let queued = try #require(text.beginInput(paste: retry, now: testNow + 0.49))
        // Expiry limits admission. The next screen read and a slow queue
        // cannot undo a claim that was already made.
        _ = text.value(now: testNow + 1) { screen }
        insertion.accept("one\ntwo")
        #expect(queued.delivery == nil)
        insertion.accept("\n")
        #expect(queued.delivery?.matches("one\ntwo\n", on: surface) == true)
    }

    @Test("The no-echo notification does not decide whether a paste is a retry", .timeLimit(.minutes(1)), arguments: [false, true])
    func retryAfterNoEchoNotification(verifiedBeforeNotification: Bool) async throws {
        let text = model(vending: [screen])
        let view = NSView()
        await withCheckedContinuation { done in
            text.insert("words", on: surface, for: view, now: testNow, send: { $0?.accept("words") }) { done.resume() }
            if verifiedBeforeNotification { _ = text.value(now: testNow + 0.01) { screen } }
        }
        if !verifiedBeforeNotification { _ = text.value(now: testNow + 0.2) { screen } }
        let retry = try pasteKey(sourcePID: 1, timestamp: testNow + 0.25)
        let delivery = text.beginInput(paste: retry, now: testNow + 0.3)?.delivery
        #expect(delivery?.matches("words", on: surface) == true)
        #expect(text.beginInput(paste: retry, now: testNow + 0.31) == nil)
    }

    @Test("Only the first paste can match the original bytes and surface generation")
    func matchingPasteDelivery() throws {
        let text = model(vending: [screen])
        text.insert("é", on: surface, for: NSView(), now: testNow, send: { $0?.accept("é") })
        _ = text.value(now: testNow + 0.01) { screen }
        let key = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        let delivery = try #require(text.beginInput(paste: key, now: testNow + 0.03)?.delivery)
        #expect(text.beginInput(paste: key, now: testNow + 0.04) == nil)
        #expect(delivery.matches("é", on: surface))
        #expect(!delivery.matches("e\u{301}", on: surface))
        #expect(!delivery.matches("é", on: .init(surfaceAddress: 1, generation: 3)))
        #expect(!delivery.matches("é", on: .init(surfaceAddress: 2, generation: 2)))
    }

    @Test("A delayed notification cannot extend a write past 500 ms", arguments: [0.25, 0.8])
    func expiredWriteCannotSuppressPaste(keyTime: TimeInterval) throws {
        let text = model(vending: [screen])
        text.insert("words", on: surface, for: NSView(), now: testNow, send: { $0?.accept("words") })
        _ = text.value(now: testNow + 0.01) { screen }
        _ = text.value(now: testNow + 0.2) { screen }
        let later = try pasteKey(sourcePID: 1, timestamp: testNow + keyTime)
        #expect(text.beginInput(paste: later, now: testNow + max(0.5, keyTime)) == nil)
    }

    @Test("Only the standard clipboard request made by the paste receives its proof of delivery",
          arguments: [GHOSTTY_CLIPBOARD_STANDARD, GHOSTTY_CLIPBOARD_SELECTION])
    func reservedPasteDelivery(location: ghostty_clipboard_e) throws {
        let view = GhosttyNSView(frame: .zero)
        let queue = view.terminalClipboardInputSequencer
        let text = view.terminalAccessibilityText
        _ = text.value(now: testNow) { screen }
        var deferred: TerminalAccessibilityText.Insertion?
        text.insert("words", on: surface, for: view, now: testNow, send: { deferred = $0 })
        _ = text.value(now: testNow + 0.01) { screen }
        let key = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        let write = try #require(text.beginInput(paste: key, now: testNow + 0.03))
        let retry = TerminalPasteRetry(write: write, changeCount: 42)
        deferred?.accept("words")

        func reserve(_ id: UInt) {
            #expect(queue.reserveRequestAdmission(id: id, epoch: 2, onOverflow: {}))
        }
        func admit(_ id: UInt) -> TerminalPasteReceipt? {
            view.beginClipboardRead(id, inputAdmission: .reserved(epoch: 2), from: location, onOverflow: {})
        }
        reserve(1)
        queue.withPasteRetry(retry) {
            queue.beginUnsequencedRequest(id: 2, epoch: 2)
            reserve(3)
        }
        let receipt = admit(3)
        if location == GHOSTTY_CLIPBOARD_STANDARD {
            #expect(receipt?.changeCount == 42)
            #expect(receipt?.delivery?.matches("words", on: surface) == true)
        } else {
            #expect(receipt == nil)
        }
        #expect(admit(1) == nil)
        #expect(admit(3) == nil)
        queue.withPasteRetry(retry) { reserve(4) }
        queue.cancelReservedRequest(id: 4, requestEpoch: 2, currentEpoch: 2, deferredInputDisposition: .discard) { _ in }
        reserve(4)
        #expect(admit(4) == nil)
        queue.withPasteRetry(retry) {}
        reserve(5)
        #expect(admit(5) == nil)
        queue.withPasteRetry(retry) {
            reserve(6)
            reserve(7)
        }
        #expect(admit(6) == nil)
        #expect(admit(7) == nil)
    }

    @Test("A paste already in the event queue when the client reads back is independent")
    func pasteBeforeReadback() throws {
        let earlier = try pasteKey(sourcePID: 1, timestamp: testNow + 0.01)
        let text = model(vending: [screen])
        text.insert("words", on: surface, for: NSView(), now: testNow, send: { $0?.accept("words") })
        _ = text.value(now: testNow + 0.02) { screen }
        #expect(text.beginInput(paste: earlier, now: testNow + 0.03) == nil)
    }

    @Test("A mouse press interrupts verification at arrival, never on replay",
          arguments: [CGMouseButton.left, .right, .center], [true, false])
    func queuedMousePress(button: CGMouseButton, beforeWrite: Bool) throws {
        let view = GhosttyNSView(frame: .zero)
        let text = view.terminalAccessibilityText
        let type: CGEventType = button == .left ? .leftMouseDown : (button == .right ? .rightMouseDown : .otherMouseDown)
        let mouse = try #require(CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button
        ))
        let click = try #require(NSEvent(cgEvent: mouse))
        try #require(click.buttonNumber == Int(button.rawValue))
        let epoch = view.terminalSurface?.runtimeSurfaceGeneration ?? .max
        view.terminalClipboardInputSequencer.beginRequest(id: 1, epoch: epoch)
        try #require(view.hasClipboardInputDeferral)
        func press() {
            switch button {
            case .left: view.mouseDown(with: click)
            case .right: view.rightMouseDown(with: click)
            default: view.otherMouseDown(with: click)
            }
        }
        if beforeWrite { press() }
        _ = text.value(now: testNow) { screen }
        text.insert("words", on: surface, for: view, now: testNow, send: { $0?.accept("words") })
        _ = text.value(now: testNow + 0.01) { screen }
        if beforeWrite { view.completeClipboardRead(1, confirmed: false) } else { press() }
        let retry = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        let delivery = text.beginInput(paste: retry, now: testNow + 0.03)?.delivery
        #expect((delivery?.matches("words", on: surface) == true) == beforeWrite)
        if !beforeWrite { view.cancelClipboardRead(1, currentEpoch: epoch, deferredInputDisposition: .discard) }
    }

    @Test("A new screen observation cannot renew an earlier verification")
    func staleReadCannotSuppressLaterInput() throws {
        let text = model(vending: [screen])
        let key = try pasteKey(sourcePID: 1, timestamp: testNow + 0.04)
        text.insert("words", on: surface, for: NSView(), now: testNow, send: { $0?.accept("words") })
        _ = text.value(now: testNow + 0.01) { screen }
        _ = text.value(now: testNow + 0.02) { screen }
        #expect(text.screenDidChange { screen + "words" })
        // The command finished and the prompt looks the same again.
        _ = text.value(now: testNow + 0.03) { screen }
        #expect(text.beginInput(paste: key, now: testNow + 0.05) == nil)
    }

    @Test("A later client's first read cannot turn an old write into a paste retry")
    func lateFirstReadCannotArmRetry() throws {
        let text = model(vending: [screen])
        let key = try pasteKey(sourcePID: 1, timestamp: testNow + 0.02)
        text.insert("yes", on: surface, for: NSView(), now: testNow, send: { $0?.accept("yes") })
        #expect(text.screenDidChange { screen + "yes" })
        _ = text.value(now: testNow + 0.01) { screen }
        #expect(text.beginInput(paste: key, now: testNow + 0.03) == nil)
    }

    @Test("A shortcut handling a key does not confirm that the terminal received the text")
    func consumedShortcutDoesNotConfirmInput() {
        let view = GhosttyNSView(frame: .zero)
        for flags in [GHOSTTY_BINDING_FLAGS_CONSUMED, GHOSTTY_BINDING_FLAGS_ALL, GHOSTTY_BINDING_FLAGS_GLOBAL] {
            var dispatched = false
            let accepted = view.sendBoundAccessibilityInput(flags, text: "x") {
                dispatched = true
                return true
            }
            #expect(dispatched)
            #expect(!accepted)
        }
        #expect(view.sendBoundAccessibilityInput(ghostty_binding_flags_e(0), text: "x") { true })
    }

    @Test("Only key events posted by another process count as foreign")
    func foreignKeyEventSource() throws {
        let hostPID = ProcessInfo.processInfo.processIdentifier
        for (sourcePID, isForeign) in [(Int64(0), false), (Int64(hostPID), false), (Int64(1), true)] {
            let cgEvent = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true))
            cgEvent.flags = [.maskCommand, .maskAlternate]
            cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: sourcePID)
            let event = try #require(NSEvent(cgEvent: cgEvent))
            #expect(GhosttyNSView.isKeyEventPostedByAnotherProcess(event) == isForeign)
        }
    }
}
