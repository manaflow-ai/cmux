import AppKit
import Carbon.HIToolbox
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import ObjectiveC.runtime
import Testing

/// A key that ends a composition: the input method commits the marked text with `insertText`, and
/// for some keys also passes the key on with `doCommand(by:)`. Korean 2-Set does that for Return
/// (`insertNewline:`) and for Backspace on the last jamo (`deleteBackward:`); the terminal must get
/// the committed text and then the key (#86083, upstream ghostty#14797). Japanese confirms a
/// conversion with Return and does not pass it on, so no Return may follow.
///
/// `keyDown` runs for real; only `interpretKeyEvents` is replaced, with the call sequence the input
/// method makes, and the bytes come from the real Ghostty encoder.
@MainActor @Suite(.serialized, .closesItsWindows)
struct TerminalIMECommitReplayTests {
    nonisolated struct Case: Sendable, CustomStringConvertible {
        let name: String
        let marked: String
        let keyCode: Int
        let characters: String
        let committed: String
        let command: String?
        let expected: String
        var description: String { name }
    }

    nonisolated static let cases: [Case] = [
        Case(name: "Korean Return commits 케 and submits", marked: "케", keyCode: kVK_Return, characters: "\r",
             committed: "케", command: "insertNewline:", expected: "케\r"),
        Case(name: "Korean Backspace on the last jamo deletes it", marked: "ㅋ", keyCode: kVK_Delete,
             characters: "\u{7f}", committed: "ㅋ", command: "deleteBackward:", expected: "ㅋ\u{7f}"),
        Case(name: "Korean Escape commits 글 and sends one Escape", marked: "글", keyCode: kVK_Escape,
             characters: "\u{1b}", committed: "글", command: "cancelOperation:", expected: "글\u{1b}"),
        Case(name: "Japanese Return only confirms", marked: "日本語", keyCode: kVK_Return, characters: "\r",
             committed: "日本語", command: nil, expected: "日本語"),
    ]

    @Test(arguments: cases)
    func committingKeyIsReplayedOnlyWhenTheInputMethodPassedItOn(_ testCase: Case) async throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let (outgoing, continuation) = AsyncStream<TerminalOutgoing>.makeStream()
        defer { continuation.finish() }
        let view = TerminalSurfaceView(io: GHOSTTY_SURFACE_IO_MANUAL,
                                       input: TerminalInputSink(continuation: continuation), session: nil)
        try #require(view.surface != nil, "libghostty created no surface")
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(window.makeFirstResponder(view))
        try #require(class_getInstanceVariable(NSApplication.self, "_currentEvent") != nil,
                     "NSApplication has no _currentEvent ivar on this macOS")

        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: testCase.characters,
            charactersIgnoringModifiers: testCase.characters, isARepeat: false, keyCode: UInt16(testCase.keyCode)))
        let fence = "|ime-replay-end|"
        try drive(view, testCase: testCase, key: key, fence: fence)
        let bytes = try #require(await Self.bytesThroughFence(outgoing, fence: Data(fence.utf8)),
                                 "\(testCase.name): no output fence within ten seconds")
        #expect(bytes == Data((testCase.expected + fence).utf8),
                "\(testCase.name): got \(String(decoding: bytes, as: UTF8.self).debugDescription)")
    }

    private func drive(_ view: TerminalSurfaceView, testCase: Case, key: NSEvent, fence: String) throws {
        let previousEvent = NSApp.currentEvent
        NSApp.setValue(key, forKey: "currentEvent")
        defer { NSApp.setValue(previousEvent, forKey: "currentEvent") }

        view.setMarkedText(testCase.marked,
                           selectedRange: NSRange(location: (testCase.marked as NSString).length, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(view.hasMarkedText())

        ScriptedInputMethod.install()
        ScriptedInputMethod.script = { client in
            client.insertText(testCase.committed as NSString, replacementRange: NSRange(location: NSNotFound, length: 0))
            if let command = testCase.command { client.doCommand(by: NSSelectorFromString(command)) }
        }
        defer { ScriptedInputMethod.script = nil }
        view.keyDown(with: key)
        #expect(!view.hasMarkedText(), "\(testCase.name) left marked text after the commit")

        view.insertText(fence as NSString, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private static func bytesThroughFence(_ stream: AsyncStream<TerminalOutgoing>, fence: Data) async -> Data? {
        await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                var bytes = Data()
                for await event in stream {
                    if case .bytes(let chunk) = event { bytes.append(chunk) }
                    if bytes.suffix(fence.count) == fence { return bytes }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }
}

/// Stands in for the system input method: while `script` is set, `interpretKeyEvents` on a
/// `TerminalSurfaceView` runs it instead of AppKit's text input; otherwise AppKit's runs.
@MainActor
private enum ScriptedInputMethod {
    static var script: ((TerminalSurfaceView) -> Void)?
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        let selector = #selector(NSResponder.interpretKeyEvents(_:))
        guard let inherited = class_getInstanceMethod(NSView.self, selector) else {
            Issue.record("NSView has no interpretKeyEvents:")
            return
        }
        typealias Interpret = @convention(c) (AnyObject, Selector, NSArray) -> Void
        let appKit = unsafeBitCast(method_getImplementation(inherited), to: Interpret.self)
        let block: @convention(block) (AnyObject, NSArray) -> Void = { receiver, events in
            MainActor.assumeIsolated {
                if let view = receiver as? TerminalSurfaceView, let script {
                    script(view)
                } else {
                    appKit(receiver, selector, events)
                }
            }
        }
        let added = class_addMethod(TerminalSurfaceView.self, selector, imp_implementationWithBlock(block),
                                    method_getTypeEncoding(inherited))
        if !added { Issue.record("TerminalSurfaceView already implements interpretKeyEvents:") }
    }
}
