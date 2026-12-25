import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeupsTestSupport
@testable import CmuxNextTerminal
import Foundation
import Testing

/// What is typed while a file or image paste uploads reaches the program after the paste, in the order it was typed,
/// and nothing else of this terminal, or of another, waits (``TerminalPasteHold``). The uploads run on a manual clock.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TerminalPasteHoldTests {
    private static let returnKey = Data([0x0D])

    /// A session on a fake remote IO whose uploads each take `upload`, and what that IO received, in order.
    private final class Harness {
        let io: ClockedPasteIO
        let session: TerminalSession

        init(clock: ManualClock, upload: Duration = .seconds(5), fails: Bool = false, echoes: Bool = false) {
            _ = NSApplication.shared
            _ = GhosttyRuntime.shared
            io = ClockedPasteIO(clock: clock, upload: upload, fails: fails, predictsEcho: echoes)
            session = TerminalSession(io: io)
        }

        var input: TerminalInputSink { session.surfaceView.bridge.takeUnretainedValue().input }
        func type(_ text: String) { input.send(Data(text.utf8)) }
        func paste(_ name: String) { #expect(session.handOffFilePaste(TerminalPasteboardContents(fileURLs: [URL(fileURLWithPath: name)]))) }
        /// Bytes as Ghostty hands them over: `typed` from a key, else from the mouse, the focus or Ghostty itself.
        func ghostty(_ text: String, typed: Bool) {
            let bridge = session.surfaceView.bridge
            let write = { text.withCString { ghosttyIOWrite(bridge.toOpaque(), $0, UInt(text.utf8.count)) } }
            if typed { bridge.takeUnretainedValue().typing(write) } else { write() }
        }
        /// How many typed bytes predictive local echo heard of, all of them drawn at the earliest from then on.
        var echoed: UInt64 { session.echo?.engine.sentBytes ?? 0 }
        /// Returns once no paste is underway and the writer sent what that released: a focus report comes back behind it.
        func settled() async throws {
            while input.pastes.any { await Task.yield() }
            input.focusGained()
            try #require(await next() == .focused, "something else went out first")
        }
        func next() async -> ClockedPasteIO.Received? {
            for await event in io.received { return event }
            return nil
        }
    }

    @Test func theCommandKeepsItsOrderAroundASlowUpload() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock)
        defer { terminal.session.close() }
        terminal.type("cp ")
        terminal.paste("/tmp/a.png")
        terminal.type("folder")
        terminal.input.send(Self.returnKey)
        #expect(await terminal.next() == .input("cp "))
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .committed("/tmp/a.png"))
        #expect(await terminal.next() == .input("folder"))
        #expect(await terminal.next() == .input("\r"))
    }

    @Test func aSecondPasteWaitsForTheTextBeforeIt() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.type(" and ")
        terminal.paste("/tmp/b.png")
        terminal.input.send(Self.returnKey)
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .committed("/tmp/a.png"))
        #expect(await terminal.next() == .input(" and "))
        #expect(await terminal.next() == .upload("/tmp/b.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .committed("/tmp/b.png"))
        #expect(await terminal.next() == .input("\r"))
    }

    /// The clock never moves here: what arrives did not wait for the upload.
    @Test func resizesFocusMouseReportsAndOtherTerminalsDoNotWait() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock), other = Harness(clock: clock)
        defer { terminal.session.close(); other.session.close() }
        terminal.paste("/tmp/a.png")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        terminal.type("held")
        terminal.input.resize(TerminalGridSize(columns: 71, rows: 23), pixelWidth: 710, pixelHeight: 460)
        #expect(await terminal.next() == .resized(71, 23))
        terminal.input.focusGained()
        #expect(await terminal.next() == .focused)
        terminal.ghostty("\u{1B}[<35;10;5M", typed: false)
        #expect(await terminal.next() == .input("\u{1B}[<35;10;5M"))
        other.type("ls")
        #expect(await other.next() == .input("ls"))
        other.input.send(Self.returnKey)
        #expect(await other.next() == .input("\r"))
    }

    @Test(arguments: ["\u{03}", "\u{1B}[99;5u", "\u{1B}[27;5;99~"])
    func controlCEndsTheUploadAndDropsWhatWaited(interrupt: String) async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        terminal.type("folder")
        terminal.paste("/tmp/b.png")
        terminal.input.send(Self.returnKey)
        terminal.type(interrupt)
        // The clock did not move: neither waited. The upload's task and the writer report in either order.
        let ended = [await terminal.next(), await terminal.next()]
        #expect(ended.contains(.cancelled("/tmp/a.png")) && ended.contains(.input(interrupt)), "\(ended)")
        terminal.type("ls")
        #expect(await terminal.next() == .input("ls"), "what waited is gone, and typing goes out at once")
        terminal.paste("/tmp/c.png")
        #expect(await terminal.next() == .upload("/tmp/c.png"), "the next paste starts")
    }

    /// A pane that closes, or an app that quits, during an upload: the upload ends and nothing typed behind it goes out,
    /// not even the text before a Return. The upload's end is the writer's last act, so nothing can follow it.
    @Test func closingThePaneEndsTheUploadAndSendsNothingThatWaited() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock)
        terminal.type("cp ")
        #expect(await terminal.next() == .input("cp "))
        terminal.paste("/tmp/a.png")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        terminal.type("folder")
        terminal.input.send(Self.returnKey)
        terminal.session.close()
        #expect(await terminal.next() == .cancelled("/tmp/a.png"))
        await terminal.io.focusGained()
        #expect(await terminal.next() == .focused, "something typed went out after the pane closed")
    }

    /// The transfer client gives up after 30 s without an answer. The text typed meanwhile arrives, but no line runs.
    @Test func aTimedOutUploadReleasesTheTextBeforeItsReturn() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, upload: .seconds(30), fails: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.type("folder")
        terminal.input.send(Self.returnKey)
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(30))
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        #expect(await terminal.next() == .input("folder"))
        // A Return typed after the failure is a person's own: it goes out.
        terminal.input.send(Self.returnKey)
        #expect(await terminal.next() == .input("\r"), "only what waited is cut")
    }

    /// `mine-trash ⌘V⏎foo⏎`: joined, the next Return would run `mine-trash foo`.
    @Test func aFailedUploadNeverJoinsTheNextLineToItsOwn() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, fails: true)
        defer { terminal.session.close() }
        terminal.type("rm ")
        #expect(await terminal.next() == .input("rm "))
        terminal.paste("/tmp/a.png")
        for text in ["\r", "foo", "\r"] { terminal.type(text) }
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        // What comes next is what is typed next: nothing of the second line went out.
        try await terminal.settled()
        terminal.type("x")
        #expect(await terminal.next() == .input("x"))
    }

    /// `cp ⌘V a⏎cp ⌘V b⏎`: the second paste belonged to the second line and goes with it.
    @Test func aFailedUploadDropsAPasteBehindTheReturn() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, fails: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.type(" a\rcp ")
        terminal.paste("/tmp/b.png")
        terminal.type(" b\r")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        #expect(await terminal.next() == .input(" a"))
        #expect(!terminal.input.pastes.any, "the dropped paste is still counted")
        terminal.type("x")
        #expect(await terminal.next() == .input("x"))
    }

    /// The line behind a second paste lacks the first one's file as well: its Return stays out too.
    @Test func aFailedUploadHoldsBackTheReturnBehindTheNextPaste() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, fails: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.paste("/tmp/b.png")
        terminal.type("x\r")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        terminal.io.fails.withLock { $0 = false }
        clock.advance(by: .seconds(5))
        // Whether an upload fails was read when it began: the first still fails.
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        #expect(await terminal.next() == .upload("/tmp/b.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .committed("/tmp/b.png"))
        #expect(await terminal.next() == .input("x"))
    }

    /// Local echo draws a key once it goes out: a waiting one never shows before its paste, so Ctrl-C and a failure
    /// have nothing to take back.
    @Test func localEchoHearsOfAWaitingKeyOnlyWhenItGoesOut() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, echoes: true)
        defer { terminal.session.close() }
        terminal.ghostty("cp ", typed: true)
        #expect(terminal.echoed == 3)
        #expect(await terminal.next() == .input("cp "))
        terminal.paste("/tmp/a.png")
        terminal.ghostty("folder", typed: true)
        #expect(terminal.echoed == 3, "echoed before the paste is there")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .committed("/tmp/a.png"))
        #expect(await terminal.next() == .input("folder"))
        #expect(terminal.echoed == 9)
    }

    @Test func localEchoNeverHearsOfWhatControlCDropped() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, echoes: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        terminal.ghostty("folder", typed: true)
        terminal.ghostty("\u{03}", typed: true)
        _ = (await terminal.next(), await terminal.next())
        #expect(terminal.echoed == 1, "only Ctrl-C itself went out")
        #expect(!terminal.input.pastes.any)
        terminal.ghostty("ls", typed: true)
        #expect(terminal.echoed == 3, "the next key is echoed at once again")
    }

    @Test func localEchoHearsOnlyTheReleasedTextAfterAFailure() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, fails: true, echoes: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.ghostty("folder\rls\r", typed: true)
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        #expect(await terminal.next() == .input("folder"))
        #expect(terminal.echoed == 6)
    }

    /// A remote terminal's own core answers a program's questions (Ghostty only mirrors its output), so no answer comes
    /// this way to wait or to be cut: cursor position, device attributes, a mode, Kitty keyboard flags, a color, DCS.
    @Test func aProgramsQuestionsDuringAnUploadAreNotAnsweredHere() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock)
        defer { terminal.session.close() }
        #expect(terminal.io.answersTerminalQueries, "an IO that uploads pastes and leaves the answers to Ghostty")
        terminal.paste("/tmp/a.png")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        let questions = "\u{1B}[6n\u{1B}[c\u{1B}[>c\u{1B}[?2004$p\u{1B}[?u\u{1B}]11;?\u{07}\u{1B}P+q544e\u{1B}\\"
        let lane = try #require(terminal.session.surfaceView.lane)
        lane.processOutput(Data(questions.utf8))
        await lane.drained()
        terminal.ghostty("\u{1B}[<35;10;5M", typed: false)
        #expect(await terminal.next() == .input("\u{1B}[<35;10;5M"), "an answer went out before the mouse report")
    }

    /// The view is replaced while a paste uploads: the text up to the first Return, or the next paste, goes to the new
    /// one, and nothing more out of the old.
    @Test func aReplacedViewHandsOverTheTextThatRunsNothing() async throws {
        for (typed, expected) in [(["folder", "\r", "ls\r"], ["folder"]), (["a", "PASTE", "b"], ["a"]), ([], [])] {
            let clock = ManualClock(), terminal = Harness(clock: clock)
            terminal.paste("/tmp/a.png")
            for text in typed { if text == "PASTE" { terminal.paste("/tmp/b.png") } else { terminal.type(text) } }
            terminal.input.focusGained()
            // The upload runs beside the writer, so either may be first.
            let begun = [await terminal.next(), await terminal.next()]
            #expect(begun.contains(.upload("/tmp/a.png")))
            #expect(begun.contains(.focused), "the writer has taken all of it")
            try await clock.waitForSleeper()
            #expect(terminal.session.closeHandingOffPaste()?.map { String(decoding: $0, as: UTF8.self) } == expected)
            #expect(await terminal.next() == .cancelled("/tmp/a.png"))
        }
        let idle = Harness(clock: ManualClock())
        idle.type("folder")
        #expect(await idle.next() == .input("folder"))
        #expect(idle.session.closeHandingOffPaste() == nil, "no paste, nothing to say")
    }

    @Test func aPasteThatFailedOutOfAWindowIsSaidOnceTheViewIsInOne() {
        let session = Harness(clock: ManualClock()).session
        session.filePasteFailed()
        #expect(session.owesPasteNotice)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { CmuxDialogCenter.shared.dismissAll(); session.close(); window.close() }
        window.contentView?.addSubview(session.view)
        #expect(!session.owesPasteNotice && CmuxDialogCenter.shared.dialogBlockingKeys(in: window, focusedArea: session.surfaceView) != nil)
    }

    @Test func onlyAControlCPressEndsAnUpload() {
        // Caps Lock on (64), and a Cyrillic layout (the third number is the Latin key).
        for press in ["\u{03}", "\u{1B}[99;5u", "\u{1B}[99;69u", "\u{1B}[99;5:1u", "\u{1B}[1089::99;5u", "\u{1B}[27;5;99~"] {
            #expect(TerminalKeyBytes.isInterrupt(Data(press.utf8)), "\(press.debugDescription)")
        }
        // c, its release, Ctrl-Shift-C, Command-C, Ctrl-D, and a control byte inside other text.
        for other in ["c", "\u{1B}[99u", "\u{1B}[99;5:3u", "\u{1B}[99;6u", "\u{1B}[99;9u", "\u{1B}[100;5u", "a\u{03}"] {
            #expect(!TerminalKeyBytes.isInterrupt(Data(other.utf8)), "\(other.debugDescription)")
        }
    }

    @Test func theTextStopsAtTheFirstReturnThatWouldRunALine() {
        func kept(_ parts: String...) -> [String] {
            TerminalKeyBytes.beforeReturn(parts.map { .bytes(Data($0.utf8)) }).map {
                guard case .bytes(let data) = $0 else { return "?" }
                return String(decoding: data, as: UTF8.self)
            }
        }
        #expect(kept("a\r", "\n", "b") == ["a"])
        #expect(kept("a", "b\nc\r") == ["a", "b"])
        for returnKey in ["\r", "\n", "\u{1B}[13u", "\u{1B}[13;2u", "\u{1B}[13;1:1u", "\u{1B}[57414u", "\u{1B}\r", "\u{1B}OM", "\u{1B}[27;5;13~"] {
            #expect(kept("x", returnKey, "y") == ["x"], "\(returnKey.debugDescription)")
        }
        // Text pasted in brackets, a Return's release, and keys that are no Return.
        #expect(kept("\u{1B}[200~one\r", "two\n\u{1B}[201~", "z", "\r") == ["\u{1B}[200~one\r", "two\n\u{1B}[201~", "z"])
        let others = ["\u{1B}[13;1:3u", "\u{1B}[A", "\u{1B}[97;5u", "\u{1B}[3~", "é"]
        #expect(kept(others[0], others[1], others[2], others[3], others[4]) == others)
    }
}

/// A fake remote terminal whose uploads each take `upload` on the test's clock, and what it received, in order.
nonisolated final class ClockedPasteIO: TerminalIO, Sendable {
    enum Received: Sendable, Equatable {
        case upload(String), committed(String), failed(String), cancelled(String)
        case input(String)
        case resized(Int, Int), focused
    }

    struct UploadFailed: Error {}

    let uploadsPasteboardFiles = true
    let events = AsyncStream<TerminalIOEvent> { $0.finish() }
    let received: AsyncStream<Received>
    let fails: Mutex<Bool>
    private let continuation: AsyncStream<Received>.Continuation
    private let clock: ManualClock
    private let upload: Duration
    let predictsEcho: Bool

    init(clock: ManualClock, upload: Duration, fails: Bool, predictsEcho: Bool) {
        self.clock = clock
        self.predictsEcho = predictsEcho
        self.upload = upload
        self.fails = Mutex(fails)
        (received, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(32))
    }

    func pasteFiles(_ payload: TerminalFilePaste) async throws {
        let name = payload.files?.first ?? "image"
        continuation.yield(.upload(name))
        let failing = fails.withLock { $0 }
        do { try await clock.sleep(for: upload) } catch {
            continuation.yield(.cancelled(name))
            throw error
        }
        guard !failing else {
            continuation.yield(.failed(name))
            throw UploadFailed()
        }
        continuation.yield(.committed(name))
    }

    func write(_ data: Data) async { continuation.yield(.input(String(decoding: data, as: UTF8.self))) }
    func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async { continuation.yield(.resized(cols, rows)) }
    func focusGained() async { continuation.yield(.focused) }
}
