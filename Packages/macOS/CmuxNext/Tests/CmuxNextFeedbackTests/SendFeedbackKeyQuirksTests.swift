import AppKit
@testable import CmuxNextFeedback
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct SendFeedbackKeyQuirksTests {
    private static func returnKey(in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: "\r", charactersIgnoringModifiers: "\r",
                                      isARepeat: false, keyCode: 36))
    }

    @Test func modifiedReturnAndActiveIMECmdReturnDoNotSubmitFeedback() throws {
        _ = NSApplication.shared
        let suite = "cmux-feedback-quirks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let log = FeedbackRequestLog()
        let view = SendFeedbackView(client: FeedbackClient(environment: [:], transport: recordingTransport(log, status: 200)),
                                    defaults: defaults, metadata: { FeedbackAppMetadata(appVersion: "1.0") }, chooseImages: { _ in })
        view.setEmail("you@example.com")
        view.setMessage("Detailed bug report.")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view

        // Modified Return when a button has focus must not submit.
        #expect(window.makeFirstResponder(view.sendButton))
        view.keyDown(with: try Self.returnKey(in: window, modifiers: [.option]))
        view.keyDown(with: try Self.returnKey(in: window, modifiers: [.shift]))
        #expect(!view.isSubmitting)

        // Cmd+Return while an NSTextView has active IME marked text must not submit.
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        view.addSubview(editor)
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        #expect(!view.performKeyEquivalent(with: try Self.returnKey(in: window, modifiers: [.command])))
        #expect(!view.isSubmitting)
    }

    @Test func disabledSendButtonSlotIgnoresControlClick() throws {
        _ = NSApplication.shared
        let suite = "cmux-feedback-slot-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let log = FeedbackRequestLog()
        let view = SendFeedbackView(client: FeedbackClient(environment: [:], transport: recordingTransport(log, status: 200)),
                                    defaults: defaults, metadata: { FeedbackAppMetadata(appVersion: "1.0") }, chooseImages: { _ in })
        view.sendButton.isEnabled = false
        let slot = try #require(view.sendButton.superview as? FeedbackSendButtonSlot)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        var clicks = 0
        slot.onDisabledClick = { clicks += 1 }
        let pt = slot.convert(CGPoint(x: slot.bounds.midX, y: slot.bounds.midY), to: nil)

        let ctrlDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [.control],
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: 1))
        slot.mouseDown(with: ctrlDown)
        #expect(clicks == 0, "Control-click on disabled send slot must not fire onDisabledClick")

        let plainDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 0, clickCount: 1, pressure: 1))
        slot.mouseDown(with: plainDown)
        #expect(clicks == 1)
    }
}
