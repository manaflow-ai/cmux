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

    /// Typing kept for the live session goes only while fresh, all of it or none (termfix-r13 D5:
    /// never a command long after it was typed, never the rest of a command alone).
    @Test func pendingTypingGoesOnlyWhileFresh() {
        var now: TimeInterval = 100
        let session = PendingTerminalSession(macName: nil, now: { now })
        session.send(Data("echo ".utf8))
        now += 4
        session.send(Data("hi\r".utf8))
        now += 5
        #expect(session.takeBuffered(typedWithin: 10) == Data("echo hi\r".utf8))
        session.send(Data("rm ".utf8))
        now += 8
        session.send(Data("x\r".utf8))
        now += 3
        #expect(session.takeBuffered(typedWithin: 10).isEmpty, "the first key was 11 s old: none of it goes")
        #expect(session.buffered.isEmpty)
        #expect(session.takeBuffered(typedWithin: 10).isEmpty)
    }
}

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
