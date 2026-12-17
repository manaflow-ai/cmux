import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A stand-in for the Mac's terminal session (`DaemonTerminalSession`).
@MainActor
private final class LiveStub: TerminalSession {
    let programName = "zsh"
    let isAlternateScreen = false
    func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
    func send(_ bytes: Data) {}
    func resize(columns: Int, rows: Int) {}
    func stop() {}
}

/// A live signed-in session never shows the scripted terminal: it needs demo
/// content (DEBUG mock mode, or the server-flagged App Review demo account).
@MainActor
@Suite struct TerminalSessionChoiceTests {
    @Test func liveSessionAlwaysWins() {
        let live = LiveStub()
        for mock in [false, true] {
            let chosen = TerminalSessionChoice.session(live: live, mockDataEnabled: mock, macName: "Studio", programName: "zsh")
            #expect(chosen === live)
        }
    }

    @Test func liveTabWithoutSessionIsConnectingNotMock() {
        let chosen = TerminalSessionChoice.session(live: nil, mockDataEnabled: false, macName: "Aziz's Mac Studio", programName: "zsh")
        #expect(chosen is PendingTerminalSession)
        #expect(!(chosen is MockTerminalSession))
        #expect(chosen.connectionState == .connecting(mac: "Aziz's Mac Studio"))
        #expect(chosen.connectionState.label == "Connecting to Aziz's Mac Studio…")
        #expect(chosen.programName == "zsh")
    }

    /// Demo content (DEBUG mock mode, or the App Review demo account in any build)
    /// gets the scripted shell and its sample files; nothing else does.
    @Test func demoShellOnlyWithDemoContent() {
        let chosen = TerminalSessionChoice.session(live: nil, mockDataEnabled: true, macName: nil, programName: "zsh")
        #expect(chosen is MockTerminalSession)
        #expect(TerminalSessionChoice.fallbackArtifactSource(mockDataEnabled: true) is MockArtifactSource)
    }

    /// The review demo's shell answers typed commands like a Mac's: no mock
    /// labels, a prompt, and output for a command it knows.
    @Test func demoShellAnswersACommand() async throws {
        let session = MockTerminalSession(playsIntro: false)
        var output = ""
        session.start { event in
            if case .output(let data) = event { output += String(decoding: data, as: UTF8.self) }
        }
        defer { session.stop() }
        try await Self.waitUntil(5) { output.contains("❯") }
        try #require(output.contains("❯"), "the demo shell never showed its prompt")
        session.send(Data("echo hello from the demo\r".utf8))
        // Twice: the typed line the shell echoes, then echo's own output.
        try await Self.waitUntil(5) { output.components(separatedBy: "hello from the demo").count > 2 }
        #expect(output.components(separatedBy: "hello from the demo").count > 2)
        session.send(Data([0x04]))
        try await Self.waitUntil(5) { output.contains("exit is disabled") }
        #expect(output.contains("exit is disabled in this session"))
        #expect(!output.contains("(mock)"))
    }

    /// The review demo's terminal opens on its last commands at once and takes the
    /// reviewer's typing right away (a typed-out intro dropped keys for seconds).
    @Test func reviewDemoShellIsReadyAtOnce() async throws {
        let chosen = TerminalSessionChoice.session(live: nil, mockDataEnabled: true, reviewDemo: true, macName: nil, programName: "zsh")
        let session = try #require(chosen as? MockTerminalSession)
        var output = ""
        session.start { event in
            if case .output(let data) = event { output += String(decoding: data, as: UTF8.self) }
        }
        defer { session.stop() }
        try await Self.waitUntil(1) { output.contains("Finished") }
        #expect(output.contains("Finished"), "the intro's build finished within a second")
        session.send(Data("echo ready\r".utf8))
        try await Self.waitUntil(2) { output.components(separatedBy: "ready").count > 2 }
        #expect(output.components(separatedBy: "ready").count > 2, "the first typed command ran")
    }

    static func waitUntil(_ seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10)) // test: polls the demo shell's output until a deadline
        }
    }

    @Test func filesAndLinksWithoutAMacSayNotConnected() async {
        let source = TerminalSessionChoice.fallbackArtifactSource(mockDataEnabled: false)
        #expect(source is UnavailableArtifactSource)
        let artifact = TerminalArtifact(reference: "README.md", kind: .markdown, order: 0)
        await #expect(throws: ArtifactUnavailable.self) { try await source.load(artifact) }
    }

    /// A page before its session takes typing like a live one: the keys wait for the live session
    /// (the surface's own reports never do).
    @Test func pendingSessionReportsConnectingAndKeepsTyping() {
        let session = PendingTerminalSession(macName: nil)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.send(Data("ls\r".utf8))
        session.sendReply(Data("\u{1b}[I".utf8))
        session.resize(columns: 80, rows: 24)
        #expect(events == [.connection(.connecting(mac: nil))])
        #expect(session.connectionState.label == "Connecting…")
        #expect(session.buffered == Data("ls\r".utf8))
        #expect(session.takeBuffered() == Data("ls\r".utf8))
        #expect(session.buffered.isEmpty)
    }

    /// Typing kept for the live session goes only within the live session's hold, all of it or
    /// none (termfix-r13 D5: never a command long after it was typed, never the rest of a command
    /// alone); what waited longer is counted for the page to say "not sent".
    @Test func pendingTypingGoesOnlyWhileFresh() {
        var now: TimeInterval = 100
        let session = PendingTerminalSession(macName: nil, hold: (seconds: 10, bytes: 16 * 1024), now: { now })
        session.send(Data("echo ".utf8))
        now += 4
        session.send(Data("hi\r".utf8))
        now += 5
        let fresh = session.handOver()
        #expect(fresh.bytes == Data("echo hi\r".utf8))
        #expect(fresh.dropped == 0)
        session.send(Data("rm ".utf8))
        now += 8
        session.send(Data("x\r".utf8))
        now += 3
        let stale = session.handOver()
        #expect(stale.bytes.isEmpty, "the first key was 11 s old: none of it goes")
        #expect(stale.dropped == 5)
        #expect(session.buffered.isEmpty)
        // A tab opened here before its Mac made it keeps everything (no hold).
        let provisional = PendingTerminalSession(macName: nil, buffersInput: true, hold: (seconds: 10, bytes: 4), now: { now })
        provisional.send(Data("long command\r".utf8))
        now += 60
        #expect(provisional.handOver().bytes == Data("long command\r".utf8))
    }

    /// Keys left waiting past the hold are dropped while the page still shows, and the page is
    /// told (its inline "not sent"); later keys are refused and said too, until the live session.
    @Test func pendingTypingPastTheHoldIsDroppedAndSaid() async throws {
        // The hold's own timer says it: the test waits for the event, not for a stretch of time (a fixed 400 ms
        // sleep lost to the 50 ms timer on a loaded simulator, ios-kit step 82f6d855d4fb, 2026-12-13).
        let session = PendingTerminalSession(macName: nil, hold: (seconds: 0.05, bytes: 16 * 1024))
        var events: [TerminalSessionEvent] = []
        let (dropped, said) = AsyncStream.makeStream(of: Void.self)
        session.start {
            events.append($0)
            if case .inputNotSent = $0 { said.yield() }
        }
        session.send(Data("make\r".utf8))
        for await _ in dropped { break }
        #expect(events.contains(.inputNotSent(bytes: 5)))
        #expect(session.buffered.isEmpty)
        session.send(Data("x".utf8))
        #expect(events.last == .inputNotSent(bytes: 1), "after a drop, keys are refused until the live session")
        #expect(session.handOver().bytes.isEmpty)
        // Past the byte cap: dropped at once.
        let paste = PendingTerminalSession(macName: nil, hold: (seconds: 10, bytes: 8))
        var pasted: [TerminalSessionEvent] = []
        paste.start { pasted.append($0) }
        paste.send(Data("123456789".utf8))
        #expect(pasted.last == .inputNotSent(bytes: 9))
        #expect(paste.buffered.isEmpty)
    }

    #if os(iOS)
    /// The page that replaces a placeholder (the Mac's session came) gets what was typed into the
    /// placeholder within the hold; what waited longer never goes, and the page says "not sent".
    @Test func theLivePageTakesFreshTypingAndSaysNotSentForStale() {
        var now: TimeInterval = 100
        let hold = (seconds: TimeInterval(10), bytes: 16 * 1024)
        func page(_ session: any TerminalSession) -> TerminalModel {
            TerminalModel(session: session, artifactSource: UnavailableArtifactSource(), title: "zsh")
        }
        let fresh = PendingTerminalSession(macName: nil, hold: hold, now: { now })
        let waiting = page(fresh)
        fresh.send(Data("ls\r".utf8))
        now += 9
        let live = RecordingSession()
        let attached = page(live)
        attached.takeOverTyped(from: waiting)
        #expect(live.sent == Data("ls\r".utf8))
        #expect(attached.composerNotice == nil)

        let stale = PendingTerminalSession(macName: nil, hold: hold, now: { now })
        let waited = page(stale)
        stale.send(Data("rm -rf build\r".utf8))
        now += 11
        let late = RecordingSession()
        let after = page(late)
        after.takeOverTyped(from: waited)
        #expect(late.sent.isEmpty, "typed 11 s before the session came: never sent")
        #expect(after.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }
    #endif
}

#if os(iOS)
/// A live session that records what it is sent.
@MainActor
private final class RecordingSession: TerminalSession {
    let programName = "zsh"
    let isAlternateScreen = false
    var sent = Data()
    func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
    func send(_ bytes: Data) { sent.append(bytes) }
    func resize(columns: Int, rows: Int) {}
    func stop() {}
}
#endif

@Suite struct TerminalConnectionStateTests {
    @Test func eventsDriveTheState() {
        let connecting = TerminalConnectionState.connecting(mac: "mini")
        #expect(!connecting.isAttached)
        #expect(connecting.applying(.title("zsh")) == connecting)
        #expect(connecting.applying(.connection(.attached)) == .attached)
        // Bytes from the Mac mean attached, even without a `.connection` event.
        #expect(connecting.applying(.output(Data("$ ".utf8))) == .attached)
        #expect(TerminalConnectionState.attached.applying(.connection(.reattaching(mac: "mini"))) == .reattaching(mac: "mini"))
        #expect(TerminalConnectionState.reattaching(mac: "mini").label == "Reattaching…")
        #expect(TerminalConnectionState.attached.label == nil)
    }
}
