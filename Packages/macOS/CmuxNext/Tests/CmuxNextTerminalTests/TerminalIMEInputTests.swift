import AppKit
import Carbon.HIToolbox
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// Script the callbacks an input method delivers at NSTextInputClient, then inspect the real
/// Ghostty encoder's outgoing bytes. This does not exercise the installed system input methods.
@MainActor @Suite(.serialized, .closesItsWindows)
struct TerminalIMEInputTests {
    nonisolated struct Commit: Sendable {
        let preedit: [String]
        let text: String
    }

    nonisolated struct Trace: Sendable {
        let name: String
        let commits: [Commit]
        var text: String { commits.map(\.text).joined() }
    }

    nonisolated static let traces: [Trace] = [
        Trace(name: "Korean 2-set", commits: [
            Commit(preedit: ["ㅇ", "아", "안"], text: "안"),
            Commit(preedit: ["ㄴ", "녀", "녕"], text: "녕"),
            Commit(preedit: ["ㅎ", "하"], text: "하"),
            Commit(preedit: ["ㅅ", "세"], text: "세"),
            Commit(preedit: ["ㅇ", "요"], text: "요"),
        ]),
        Trace(name: "Japanese kana-kanji", commits: [
            Commit(preedit: ["に", "にほ", "にほんご", "日本語"], text: "日本語"),
        ]),
        Trace(name: "Simplified Chinese pinyin", commits: [
            Commit(preedit: ["n", "ni", "nihao", "你好"], text: "你好"),
        ]),
        Trace(name: "Vietnamese Telex", commits: [
            Commit(preedit: ["tie", "tiê", "tiên", "tiêng", "tiếng"], text: "tiếng"),
            Commit(preedit: [" "], text: " "),
            Commit(preedit: ["Vie", "Viê", "Viêt", "Việt"], text: "Việt"),
        ]),
    ]

    @Test(arguments: traces)
    func markedTextCommitsOnceThenOneReturnProducesOneCarriageReturn(_ trace: Trace) async throws {
        try await checkInput(keyCode: kVK_Return, characters: "\r", expected: trace.text + "\r") { view, enter in
            try driveInput(view, trace: trace, enter: enter)
        }
    }

    /// Korean 2-Set can finish the last consonant and ask the client to delete it in the
    /// same keyDown. A commit alone or a cancelled preedit must never erase earlier input.
    @Test func backspaceAfterMarkedText() async throws {
        try await checkInput(keyCode: kVK_Delete, characters: "\u{7f}", expected: "Aㄱ\u{7f}ㄴ") { view, key in
            let none = NSRange(location: NSNotFound, length: 0)
            func mark(_ text: String) {
                view.setMarkedText(text, selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
            }
            view.insertText("A", replacementRange: none)
            mark("ㄱ")
            view.handleKeyDown(key) { _ in
                view.insertText("ㄱ", replacementRange: none)
                view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
            }
            #expect(!view.hasMarkedText())

            // A second key must not inherit the first one's delete request.
            mark("ㄴ")
            view.handleKeyDown(key) { _ in view.insertText("ㄴ", replacementRange: none) }
            mark("ㄷ")
            view.handleKeyDown(key) { _ in
                view.insertText("", replacementRange: none)
                view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
            }
            mark("가")
            view.handleKeyDown(key) { _ in mark("ㄱ") }
            #expect(view.markedText.string == "ㄱ")
            mark("に")
            view.handleKeyDown(key) { _ in view.unmarkText() }
            #expect(!view.hasMarkedText())
        }
    }

    /// The key encoding a program asks for. Claude Code turns on the kitty keyboard protocol.
    nonisolated enum KeyMode: String, CaseIterable, Sendable {
        case legacy, kitty, kittyReportAll

        /// What the program writes to the terminal to choose the mode.
        var request: String {
            switch self {
            case .legacy: ""
            case .kitty: "\u{1b}[>1u"
            case .kittyReportAll: "\u{1b}[>9u"
            }
        }

        /// Ghostty's encoding of a plain Return press.
        var enter: String { self == .kittyReportAll ? "\u{1b}[13u" : "\r" }
    }

    /// Korean 2-Set commits the open syllable on Return, then hands Return back as
    /// insertNewline:. The terminal used to drop that command, so Return only committed.
    @Test(arguments: KeyMode.allCases)
    func returnAfterComposingHangulCommitsAndSendsReturn(_ mode: KeyMode) async throws {
        try await checkInput(keyCode: kVK_Return, characters: "\r", expected: "한" + mode.enter + "!", mode: mode) { view, enter in
            let none = NSRange(location: NSNotFound, length: 0)
            for preedit in ["ㅎ", "하", "한"] {
                view.setMarkedText(preedit, selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
            }
            view.handleKeyDown(enter) { _ in
                view.insertText("한", replacementRange: none)
                view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
            #expect(!view.hasMarkedText())
            // The next key must not inherit the handed-back Return.
            view.handleKeyDown(enter) { _ in view.insertText("!", replacementRange: none) }
        }
    }

    @Test(arguments: KeyMode.allCases)
    func returnWithoutCompositionSendsOneReturn(_ mode: KeyMode) async throws {
        try await checkInput(keyCode: kVK_Return, characters: "\r", expected: mode.enter, mode: mode) { view, enter in
            view.handleKeyDown(enter) { _ in view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        }
    }

    /// Japanese (like Chinese, in Apple's input methods, iTerm2 and Ghostty) confirms the
    /// conversion on Return without handing Return back: a second Return sends it.
    @Test(arguments: KeyMode.allCases)
    func japanesePreeditReturnOnlyCommits(_ mode: KeyMode) async throws {
        try await checkInput(keyCode: kVK_Return, characters: "\r", expected: "日本語" + mode.enter, mode: mode) { view, enter in
            let none = NSRange(location: NSNotFound, length: 0)
            for preedit in ["に", "にほんご", "日本語"] {
                view.setMarkedText(preedit, selectedRange: NSRange(location: (preedit as NSString).length, length: 0),
                                   replacementRange: none)
            }
            view.handleKeyDown(enter) { _ in view.insertText("日本語", replacementRange: none) }
            #expect(!view.hasMarkedText())
            view.handleKeyDown(enter) { _ in view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        }
    }

    private func checkInput(keyCode: Int, characters: String, expected: String, mode: KeyMode = .legacy,
                            drive: (TerminalSurfaceView, NSEvent) throws -> Void) async throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let (outgoing, continuation) = AsyncStream<TerminalOutgoing>.makeStream()
        defer { continuation.finish() }
        let view = TerminalSurfaceView(io: GHOSTTY_SURFACE_IO_MANUAL,
                                       input: TerminalInputSink(continuation: continuation), session: nil)
        let surface = try #require(view.surface, "libghostty created no surface")
        if !mode.request.isEmpty {
            mode.request.withCString { ghostty_surface_process_output(surface, $0, UInt(mode.request.utf8.count)) }
        }
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(window.makeFirstResponder(view))

        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: UInt16(keyCode)))
        // KeyDownDispatchTests uses this guarded seam: postEvent/nextEvent terminated the
        // fleet's macOS 26 test process. insertText intentionally requires a current event.
        try #require(class_getInstanceVariable(NSApplication.self, "_currentEvent") != nil,
                     "NSApplication has no _currentEvent ivar on this macOS")
        let fence = "|ime-probe-end|"
        try withCurrentEvent(key) {
            try drive(view, key)
            // A final text callback is an ordered fence in the same Ghostty input stream.
            view.insertText(fence as NSString, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let bytes = try #require(await Self.bytesThroughFence(outgoing, fence: Data(fence.utf8)),
                                 "No output fence within ten seconds")
        #expect(bytes == Data((expected + fence).utf8), "Received \(bytes as NSData)")
    }

    /// Restore the event before awaiting the Ghostty IO thread.
    private func withCurrentEvent(_ event: NSEvent, perform: () throws -> Void) throws {
        let previousEvent = NSApp.currentEvent
        NSApp.setValue(event, forKey: "currentEvent")
        defer { NSApp.setValue(previousEvent, forKey: "currentEvent") }
        try #require(NSApp.currentEvent === event)
        try perform()
    }

    private func driveInput(_ view: TerminalSurfaceView, trace: Trace, enter: NSEvent) throws {
        for commit in trace.commits {
            for preedit in commit.preedit {
                view.setMarkedText(preedit, selectedRange: NSRange(location: (preedit as NSString).length, length: 0),
                                   replacementRange: NSRange(location: NSNotFound, length: 0))
                #expect(view.hasMarkedText())
                #expect(view.markedText.string == preedit)
            }
            view.insertText(commit.text as NSString, replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(!view.hasMarkedText(), "\(trace.name) left stale preedit after a commit")
        }
        view.keyDown(with: enter)
        view.keyUp(with: try #require(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: enter.timestamp + 0.01,
            windowNumber: enter.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return))))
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

    /// Korean 2-Set checks the client's caret and the text under its marked range while a syllable
    /// is open. The view used to answer (0,0) and no text, or a terminal selection's range and text
    /// when one was on screen, so the IME saw a document that did not hold its syllable, committed
    /// 녀 and began a new one with the final ㅇ: 안녕 arrived as 안녀ㅇ. While composing, the marked
    /// text owns both answers (classic cmux #3574); with no composition the selection answers again
    /// (dictation, Quick Look).
    @Test(arguments: [false, true])
    func markedTextOwnsCaretAndSubstringWhileComposing(withTerminalSelection: Bool) throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let (_, continuation) = AsyncStream<TerminalOutgoing>.makeStream()
        defer { continuation.finish() }
        let view = TerminalSurfaceView(io: GHOSTTY_SURFACE_IO_MANUAL,
                                       input: TerminalInputSink(continuation: continuation), session: nil)
        let surface = try #require(view.surface, "libghostty created no surface")
        var selection: TerminalSelection?
        if withTerminalSelection {
            let output = "selected terminal text"
            output.withCString { ghostty_surface_process_output(surface, $0, UInt(output.utf8.count)) }
            view.performBindingAction("select_all")
            selection = try #require(TerminalSelection.read(surface), "select_all left no terminal selection")
        }

        view.setMarkedText("녀", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.markedRange() == NSRange(location: 0, length: 1))
        #expect(view.selectedRange() == NSRange(location: 1, length: 0),
                "the caret must be the input method's, after the marked syllable")
        var actual = NSRange(location: NSNotFound, length: 0)
        #expect(view.attributedSubstring(forProposedRange: view.markedRange(), actualRange: &actual)?.string == "녀",
                "the marked range must read back the syllable being composed")
        #expect(actual == NSRange(location: 0, length: 1))
        #expect(view.accessibilitySelectedTextRange() == view.selectedRange())

        view.setMarkedText("녕", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.selectedRange() == NSRange(location: 1, length: 0))
        #expect(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 5), actualRange: nil)?.string == "녕",
                "a query past the syllable is clamped to it")

        view.unmarkText()
        #expect(view.selectedRange() == (selection?.range ?? NSRange()), "with no composition the terminal selection answers again")
        if let selection {
            #expect(view.attributedSubstring(forProposedRange: selection.range, actualRange: nil)?.string == selection.text)
        }
    }

    @Test func composingReturnIsFilteredUntilTheFollowingPlainReturn() {
        #expect(GhosttyInput.isComposingControl("\r", composing: true))
        #expect(!GhosttyInput.isComposingControl("\r", composing: false))
        #expect(GhosttyInput.isComposingControl("\u{1b}", composing: true))
        #expect(!GhosttyInput.isComposingControl("\u{1b}", composing: false))
    }

    @Test func candidateNavigationReplaysOnlyAfterCommit() throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)),
                charactersIgnoringModifiers: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)),
                isARepeat: false,
                keyCode: UInt16(kVK_DownArrow)
            )
        )
        #expect(GhosttyInput.shouldReplayAfterCommit(event))
        let left = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)),
                charactersIgnoringModifiers: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)),
                isARepeat: false,
                keyCode: UInt16(kVK_LeftArrow)
            )
        )
        #expect(!GhosttyInput.shouldReplayAfterCommit(left))
    }
}
