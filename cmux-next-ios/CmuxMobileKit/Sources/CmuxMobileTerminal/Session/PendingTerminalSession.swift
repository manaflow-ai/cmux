import CmuxMobileArtifacts
import Foundation

/// A terminal tab whose session on the Mac does not exist yet (the link or
/// the workspace tree is still coming). Its page is whole (the key row and
/// the composer take input as on a live page) and shows the page as last
/// seen, or the skeleton; the tab's host is replaced by the live session once
/// there is one, and what was typed meanwhile goes to it: all of it for a tab
/// this phone opened before its Mac made it (`buffersInput`), else only while
/// fresh (``takeBuffered(typedWithin:)``), as the live session holds keys
/// typed before its attach.
@MainActor
public final class PendingTerminalSession: TerminalSession {
    public let programName: String
    public let macName: String?
    public var isAlternateScreen: Bool { false }
    public var connectionState: TerminalConnectionState { .connecting(mac: macName) }
    /// Keeps all input for the live session (a tab opened here before its Mac made it).
    public let buffersInput: Bool
    /// What was typed while waiting, in order.
    public private(set) var buffered = Data()
    /// When the first byte of ``buffered`` was typed (system uptime).
    public private(set) var bufferedSince: TimeInterval?
    private let now: () -> TimeInterval

    /// `programName`: the tab's title; a folder title (the daemon's shell
    /// tabs) or none reads "terminal", as the live session does.
    public init(macName: String?, programName: String = "terminal", buffersInput: Bool = false,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.macName = macName
        self.buffersInput = buffersInput
        self.now = now
        let isFolder = programName.hasPrefix("/") || programName.hasPrefix("~") || programName.isEmpty
        self.programName = isFolder ? "terminal" : programName
    }

    public func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        handler(.connection(connectionState))
    }

    /// Nothing to send to yet: kept for the live session.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        if buffered.isEmpty { bufferedSince = now() }
        buffered.append(bytes)
    }

    /// The surface's own reports (a scroll's wheel, a tap's click, replies to
    /// terminal queries) are no keys anyone typed: never kept for the Mac.
    public func sendReply(_ bytes: Data) {}

    /// Hands over what was typed while waiting, once.
    public func takeBuffered() -> Data {
        defer {
            buffered = Data()
            bufferedSince = nil
        }
        return buffered
    }

    /// Hands over what was typed while waiting, once, if its first key was
    /// typed at most `limit` ago; else none of it (never only the newest
    /// part: the rest of a command must not run alone), so a command never
    /// runs long after it was typed (termfix-r13 D5).
    public func takeBuffered(typedWithin limit: TimeInterval) -> Data {
        let since = bufferedSince
        let typed = takeBuffered()
        guard let since, now() - since <= limit else { return Data() }
        return typed
    }

    public func resize(columns: Int, rows: Int) {}
    public func stop() {}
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
        buffersInput: Bool = false
    ) -> any TerminalSession {
        if let live { return live }
        // The review demo account: the terminal opens on its last commands, ready for typing.
        if reviewDemo { return MockTerminalSession(instantIntro: true) }
        if mockDataEnabled {
            #if DEBUG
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
        return PendingTerminalSession(macName: macName, programName: programName, buffersInput: buffersInput)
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
