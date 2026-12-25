import CmuxMobileArtifacts
import Foundation

/// A terminal tab whose session on the Mac does not exist yet (the link or
/// the workspace tree is still coming). Its page is whole (the key row and
/// the composer take input as on a live page) and shows the page as last
/// seen, or its loading mark; the tab's host is replaced by the live session once
/// there is one, and what was typed meanwhile goes to it: all of it for a tab
/// this phone opened before its Mac made it (`buffersInput`), else under the
/// live session's own hold (`hold`): keys wait at most that long, all of them
/// are dropped past it and the page says so ("not sent", inline above the
/// composer field), never a command long after it was typed (termfix-r13 D5).
@MainActor
public final class PendingTerminalSession: TerminalSession {
    public let programName: String
    public let macName: String?
    public var isAlternateScreen: Bool { false }
    public var connectionState: TerminalConnectionState { .connecting(mac: macName) }
    /// Keeps all input for the live session (a tab opened here before its Mac made it).
    public let buffersInput: Bool
    /// How long typed keys wait for the Mac's session, and how many bytes of
    /// them, before all are dropped (the live session's hold,
    /// `DaemonTerminalSession.inputHoldLimit` and `inputHoldBytes`); nil keeps
    /// them all (`buffersInput`).
    public let hold: (seconds: TimeInterval, bytes: Int)?
    /// What was typed while waiting, in order.
    public private(set) var buffered = Data()
    /// When the first byte of ``buffered`` was typed (system uptime).
    public private(set) var bufferedSince: TimeInterval?
    /// Keys were dropped: everything typed until the live session comes is
    /// refused too (said each time), so no fragment of a command reaches the
    /// shell after the rest was dropped, as the live session refuses until its
    /// next attach.
    public private(set) var refusing = false
    private var handler: (@MainActor (TerminalSessionEvent) -> Void)?
    private let now: () -> TimeInterval

    /// `programName`: the tab's title; a folder title (the daemon's shell
    /// tabs) or none reads "terminal", as the live session does.
    public init(macName: String?, programName: String = "terminal", buffersInput: Bool = false,
                hold: (seconds: TimeInterval, bytes: Int)? = nil,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.macName = macName
        self.buffersInput = buffersInput
        self.hold = buffersInput ? nil : hold
        self.now = now
        let isFolder = programName.hasPrefix("/") || programName.hasPrefix("~") || programName.isEmpty
        self.programName = isFolder ? "terminal" : programName
    }

    public func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        self.handler = handler
        handler(.connection(connectionState))
    }

    /// Nothing to send to yet: kept for the live session, under ``hold``.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        if refusing {
            handler?(.inputNotSent(bytes: bytes.count))
            return
        }
        if buffered.isEmpty {
            bufferedSince = now()
            if let hold {
                // Dropped once too old to send, while the person still remembers typing,
                // not when the session comes.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(hold.seconds))
                    self?.expire()
                }
            }
        }
        buffered.append(bytes)
        if let hold, buffered.count > hold.bytes { drop() }
    }

    /// The surface's own reports (a scroll's wheel, a tap's click, replies to
    /// terminal queries) are no keys anyone typed: never kept for the Mac.
    public func sendReply(_ bytes: Data) {}

    /// Hands over what was typed while waiting, once (all of it: no ``hold``
    /// check; ``handOver()`` makes it).
    public func takeBuffered() -> Data {
        defer {
            buffered = Data()
            bufferedSince = nil
        }
        return buffered
    }

    /// Hands over what was typed while waiting, once, if its first key is
    /// still within ``hold``; else none of it (never only the newest part:
    /// the rest of a command must not run alone), and `dropped` counts it for
    /// the page to say "not sent".
    public func handOver() -> (bytes: Data, dropped: Int) {
        if let hold, let since = bufferedSince, now() - since >= hold.seconds {
            let dropped = buffered.count
            buffered = Data()
            bufferedSince = nil
            refusing = true
            return (Data(), dropped)
        }
        return (takeBuffered(), 0)
    }

    /// Keys older than ``hold``: all are dropped and the page is told.
    func expire() {
        guard let hold, let since = bufferedSince, now() - since >= hold.seconds else { return }
        drop()
    }

    private func drop() {
        let dropped = buffered.count
        buffered = Data()
        bufferedSince = nil
        refusing = true
        guard dropped > 0 else { return }
        handler?(.inputNotSent(bytes: dropped))
    }

    public func resize(columns: Int, rows: Int) {}
    /// The page is gone (the live session replaced it): nothing more is said to it.
    public func stop() { handler = nil }
}

/// Picks a terminal tab's session and artifact source. A live session always
/// wins; without one the tab is honest about connecting. The scripted shell is
/// used only when the caller asks for demo content: DEBUG mock mode, or the App
/// Review demo account (server-flagged, in every build).
@MainActor
public enum TerminalSessionChoice {
    /// Whether this build has the developer mock mode (DEBUG only). The review demo
    /// account's shell does not depend on it.
    public nonisolated static var mockCompiledIn: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// `live`: the Mac's session for the tab, when it exists. `mockDataEnabled`:
    /// demo content (Settings → Developer → Mock or a mock launch in DEBUG; the
    /// review demo account in any build).
    public static func session(
        live: (any TerminalSession)?,
        mockDataEnabled: Bool,
        reviewDemo: Bool = false,
        macName: String?,
        programName: String,
        buffersInput: Bool = false,
        hold: (seconds: TimeInterval, bytes: Int)? = nil
    ) -> any TerminalSession {
        if let live { return live }
        // The review demo account: the terminal opens on its last commands, ready for typing.
        if reviewDemo { return MockTerminalSession(instantIntro: true) }
        if mockDataEnabled {
            #if DEBUG
            // `-CmuxMobileHostGridDemo 120x24,tui` without the terminal demo's own root: every mock
            // tab is a Mac grid wider than the phone (WorkspaceEdgeBackSwipeUITests' wide TUI).
            if let wide = TerminalHostGridDemoSession.requestedSpec.flatMap(TerminalHostGridDemoSession.init(spec:)) { return wide }
            // A Codex-like inline TUI streaming history (reproduction harness).
            if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-term-fake-codex") { return FakeCodexSession() }
            if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-term-fake-codex-idle") { return FakeCodexSession(idleRedraw: true) }
            // `-cmux-mobile-term-no-intro`: the prompt at once, no scripted commands (LaunchTTIUITests types into it).
            let intro = !ProcessInfo.processInfo.arguments.contains("-cmux-mobile-term-no-intro")
            return MockTerminalSession(playsIntro: intro, roundTrip: .milliseconds(Self.mockRoundTripMilliseconds))
            #else
            return MockTerminalSession(instantIntro: true)
            #endif
        }
        return PendingTerminalSession(macName: macName, programName: programName, buffersInput: buffersInput, hold: hold)
    }

    #if DEBUG
    /// `-cmux-mobile-term-rtt-ms N`: the mock shell answers N ms after each key.
    static var mockRoundTripMilliseconds: Int {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-cmux-mobile-term-rtt-ms"), flag + 1 < arguments.count else { return 0 }
        return max(0, Int(arguments[flag + 1]) ?? 0)
    }
    #endif

    /// Files and Links for a tab with no live source: the sample files with demo
    /// content, else an empty source that says the Mac is not connected.
    public static func fallbackArtifactSource(mockDataEnabled: Bool) -> any ArtifactSource {
        if mockDataEnabled { return MockArtifactSource() }
        return UnavailableArtifactSource()
    }
}
