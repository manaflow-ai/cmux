import AppKit
import CmuxNextCompat
import CmuxNextWakeupsTestSupport
@testable import CmuxNextTerminal
import Foundation
import Testing

/// What is typed while a file or image paste uploads reaches the program after the paste, in the order it was typed,
/// and nothing else of this terminal, or of another, waits (``TerminalPasteHold``). The uploads run on a manual clock.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TerminalPasteHoldTests {
    private static let returnKey = Data([0x0D])
    private static let controlC = Data([0x03])
    private static let mouse = Data("\u{1B}[<35;10;5M".utf8)

    /// A session on a fake remote IO whose uploads each take `upload`, and what that IO received, in order.
    private final class Harness {
        let io: ClockedPasteIO
        let session: TerminalSession
        private var events: AsyncStream<ClockedPasteIO.Received>.AsyncIterator

        init(clock: ManualClock, upload: Duration = .seconds(5), fails: Bool = false) {
            _ = NSApplication.shared
            _ = GhosttyRuntime.shared
            io = ClockedPasteIO(clock: clock, upload: upload, fails: fails)
            session = TerminalSession(io: io)
            events = io.received.makeAsyncIterator()
        }

        var input: TerminalInputSink { session.surfaceView.bridge.takeUnretainedValue().input }
        func type(_ text: String) { input.send(Data(text.utf8)) }
        func paste(_ name: String) { #expect(session.handOffFilePaste(TerminalPasteboardContents(fileURLs: [URL(fileURLWithPath: name)]))) }
        func next() async -> ClockedPasteIO.Received? { await events.next(isolation: MainActor.shared) }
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
        terminal.input.send(Self.mouse)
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

    /// The transfer client gives up after 30 s without an answer. The text typed meanwhile arrives, but no line runs.
    @Test func aTimedOutUploadReleasesTheTextWithoutItsReturn() async throws {
        let clock = ManualClock(), terminal = Harness(clock: clock, upload: .seconds(30), fails: true)
        defer { terminal.session.close() }
        terminal.paste("/tmp/a.png")
        terminal.type("folder")
        terminal.input.send(Self.returnKey)
        terminal.type("\u{1B}[13u")
        #expect(await terminal.next() == .upload("/tmp/a.png"))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(30))
        #expect(await terminal.next() == .failed("/tmp/a.png"))
        #expect(await terminal.next() == .input("folder"))
        // A Return typed after the failure is a person's own: it goes out.
        terminal.input.send(Self.returnKey)
        #expect(await terminal.next() == .input("\r"), "only the held Returns are dropped")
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

    @Test func onlyAWholeReportPassesAndOnlyAControlCPressEnds() {
        for report in ["\u{1B}[<0;1;1m", "\u{1B}[M !!", "\u{1B}[32;10;10M", "\u{1B}[I", "\u{1B}[O", "\u{1B}[I\u{1B}[<0;1;1M"] {
            #expect(TerminalInputBytes.isReport(Data(report.utf8)), "\(report.debugDescription)")
        }
        for typed in ["", "a", "\r", "\u{1B}", "\u{1B}[A", "\u{1B}[1;5A", "\u{1B}OM", "\u{1B}[97u", "\u{1B}[200~x\u{1B}[201~", "\u{1B}[<0;1;1Mx"] {
            #expect(!TerminalInputBytes.isReport(Data(typed.utf8)), "\(typed.debugDescription)")
        }
        // Caps Lock on (64), and a Cyrillic layout (the third number is the Latin key).
        for press in ["\u{03}", "\u{1B}[99;5u", "\u{1B}[99;69u", "\u{1B}[99;5:1u", "\u{1B}[1089::99;5u", "\u{1B}[27;5;99~"] {
            #expect(TerminalInputBytes.isInterrupt(Data(press.utf8)), "\(press.debugDescription)")
        }
        // c, its release, Ctrl-Shift-C, Command-C, Ctrl-D, and a control byte inside other text.
        for other in ["c", "\u{1B}[99u", "\u{1B}[99;5:3u", "\u{1B}[99;6u", "\u{1B}[99;9u", "\u{1B}[100;5u", "a\u{03}"] {
            #expect(!TerminalInputBytes.isInterrupt(Data(other.utf8)), "\(other.debugDescription)")
        }
    }

    @Test func aReturnInsideABracketedPasteIsTextAndStays() {
        func kept(_ parts: String...) -> [String] {
            TerminalInputBytes.withoutReturns(parts.map { .bytes(Data($0.utf8)) }).map {
                guard case .bytes(let data) = $0 else { return "?" }
                return String(decoding: data, as: UTF8.self)
            }
        }
        #expect(kept("a\r", "\n", "b") == ["a", "b"])
        #expect(kept("\u{1B}[200~one\r", "two\n\u{1B}[201~", "\r") == ["\u{1B}[200~one\r", "two\n\u{1B}[201~"])
        #expect(kept("\u{1B}[13;2u", "\u{1B}\r", "\u{1B}OM", "\u{1B}[27;5;13~") == [])
        #expect(kept("\u{1B}[A", "\u{1B}[97;5u", "\u{1B}[3~", "é") == ["\u{1B}[A", "\u{1B}[97;5u", "\u{1B}[3~", "é"])
    }
}

private nonisolated final class ClockedPasteIO: TerminalIO, Sendable {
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

    init(clock: ManualClock, upload: Duration, fails: Bool) {
        self.clock = clock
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
