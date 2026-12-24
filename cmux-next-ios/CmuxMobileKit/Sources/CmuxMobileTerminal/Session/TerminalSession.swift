import Foundation

/// What a terminal session reports to the screen.
public enum TerminalSessionEvent: Sendable, Equatable {
    /// Bytes the program wrote (the PTY output, or the owner's mirrored stream).
    case output(Data)
    /// The program entered (true) or left (false) the alternate screen. The
    /// screen switches between native scrollback (false) and TUI mode (true).
    case alternateScreen(Bool)
    /// The window title the program set (OSC 0/2), or the program name.
    case title(String)
    /// The terminal's process exited (the Mac said so): the page's top toast says "Process
    /// exited", the Mac's own status line. Nothing is written into the terminal: the phone shows
    /// only what the Mac's terminal shows.
    case exited(code: Int32)
    /// The Mac no longer has this terminal (its tab closed), or the stream ended with nothing to
    /// ask the Mac about it by: said in the page's top toast, never into the terminal.
    case closedOnMac
    /// The session's link to the Mac's terminal changed (see ``TerminalConnectionState``).
    case connection(TerminalConnectionState)
    /// Keys typed while the terminal was unreachable were dropped, not sent
    /// late (a command must never run long after it was typed).
    case inputNotSent(bytes: Int)
    /// Keys the person typed reached the Mac's terminal (its `send` was
    /// answered without an error). Never said for the terminal's own replies.
    case inputSent(bytes: Int)
    /// The Mac's terminal has this grid from here on in the byte stream
    /// (`vt-state`, `resized`): the bytes after it are drawn for it, so the
    /// screen resizes its mirror (columns) and places it (rows) at exactly
    /// this point.
    case hostGrid(columns: Int, rows: Int)
    /// The device that sets the Mac's grid changed (its name, or nil when it
    /// is this phone or unknown), for the letterbox note.
    case hostGridOwner(String?)
}

/// Whether the screen shows the Mac's terminal yet. Anything but `attached`
/// draws the honest placeholder (the page as last seen, or the terminal's
/// loading mark), never made-up output.
public enum TerminalConnectionState: Sendable, Equatable {
    /// No terminal on the Mac yet: the link, the workspace tree or the first
    /// attach is still coming. `mac` names the Mac when it is known.
    case connecting(mac: String?)
    /// Was attached; the link dropped and the session is attaching again.
    case reattaching(mac: String?)
    /// The Mac is offline or out of reach for longer than a blip: the page
    /// keeps its last frame and says so, and attaches again by itself when
    /// the Mac is back.
    case offline(mac: String?)
    /// Attachment failed; diagnostic output is not a successful connection.
    case failed(message: String)
    /// Someone disconnected this view on purpose (another device, the Mac's person; or another
    /// view took its place). The terminal runs on; only the person attaches again (Retry, or a
    /// key). `line` is what the page's top toast says ("Taken over by Tim's iPad").
    case disconnected(line: String)
    /// Attached: the screen mirrors the Mac's terminal.
    case attached

    public var isAttached: Bool { self == .attached }

    /// The state after `event`: a `.connection` event sets it, and bytes from
    /// the Mac mean the terminal is attached (even from a session that sends
    /// no `.connection` events).
    public func applying(_ event: TerminalSessionEvent) -> TerminalConnectionState {
        switch event {
        case .connection(let state): state
        case .output: .attached
        default: self
        }
    }

    /// Whether a tab's grid card shows the connecting placeholder (spinner
    /// and label): only once its session was started (its page was laid
    /// out). A tab not opened in this launch has no session yet, so a spinner
    /// there never ends (D5, T-TABS-02): it shows its saved frame, or the
    /// static placeholder.
    public func cardShowsConnecting(sessionStarted: Bool) -> Bool {
        !isAttached && sessionStarted
    }

    /// The placeholder's label ("Connecting to Aziz's Mac Studio…", "Reattaching…").
    public var label: String? {
        switch self {
        case .connecting(let mac):
            guard let mac, !mac.isEmpty else { return "Connecting…" }
            return "Connecting to \(mac)…"
        case .reattaching:
            return "Reattaching…"
        case .offline(let mac):
            guard let mac, !mac.isEmpty else { return "Your Mac is offline" }
            return "\(mac) is offline"
        case .failed(let message):
            return message
        case .disconnected(let line):
            return line
        case .attached:
            return nil
        }
    }

    /// The quiet line in the page's top toast once an outage has lasted
    /// `LinkNoticeGrace.delay` (nil: attached). Plain words, never a
    /// transport error ("daemon channel closed").
    public var quietLine: String? {
        func named(_ mac: String?) -> String { mac.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac" }
        switch self {
        case .connecting(let mac): return "Connecting to \(named(mac))…"
        case .reattaching(let mac): return "Reconnecting to \(named(mac))…"
        case .offline: return label
        case .failed: return "Can't reach this terminal"
        case .disconnected(let line): return line
        case .attached: return nil
        }
    }

    /// Whether a page with nothing of its terminal to show is loading it (the link is on its way,
    /// or up with the rows still to draw): its loading mark moves. An offline Mac or a failed
    /// attach is not a wait; the mark rests and the page's line says what happened.
    public var marksLoading: Bool { isReaching || isAttached }

    /// Whether the link is on its way (connecting or reconnecting), not given up or offline: the
    /// quiet line's spinner shows only then.
    public var isReaching: Bool {
        switch self {
        case .connecting, .reattaching: true
        case .offline, .failed, .disconnected, .attached: false
        }
    }

    /// A dropped tab (reattaching, or its Mac offline): a warm surface keeps
    /// its last frame live and readable under no overlay; the title pill says
    /// what is going on.
    public var keepsWarmFrame: Bool {
        switch self {
        case .reattaching, .offline, .failed, .disconnected: true
        case .connecting, .attached: false
        }
    }

    /// Whether the placeholder shows a spinner: not for an offline Mac,
    /// which nothing on the phone is waiting on.
    public var showsProgress: Bool {
        if case .offline = self { return false }
        if case .failed = self { return false }
        if case .disconnected = self { return false }
        return true
    }

    /// Why the composer's Send did not go (nil: it goes). The text stays in
    /// the composer: a command must never run long after it was typed
    /// (termfix-r13 D5, T-INPUT-17). A reattach (a blip) is not refused: the
    /// send waits in the session's bounded hold (`inputHoldLimit`) and goes
    /// once the terminal is back, or comes back to the composer if it never
    /// comes (``TerminalSessionEvent/inputNotSent(bytes:)``).
    public var composerNotSentNotice: String? {
        func named(_ mac: String?) -> String { mac.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac" }
        switch self {
        case .attached: return nil
        case .offline(let mac): return "Not sent: \(named(mac)) is offline. Send again when it's back."
        case .failed(let message): return message
        // A first attach usually lands within a few hundred ms: the send
        // goes to the session, which holds it that long and says so if the
        // terminal never came (r13 review: a quick Send on a new tab was refused).
        case .connecting: return nil
        case .reattaching: return nil
        // A send takes the view back (the session attaches again) and goes once it is attached.
        case .disconnected: return nil
        }
    }

    /// Said once keys typed during an outage were dropped (``TerminalSessionEvent/inputNotSent(bytes:)``).
    public static let inputNotSentNotice = "Keys typed while your Mac was unreachable were not sent."

    /// The composer notice once keys typed into this terminal reached the Mac
    /// (``TerminalSessionEvent/inputSent(bytes:)``): "keys were not sent" goes,
    /// since the terminal answers again, but not before it was on screen for
    /// ``inputNotSentNoticeHold`` (`shownFor`: how long it has been). It outlives
    /// the link's return on purpose (the lost keys are still news then). A
    /// notice about the composer's own send stays for the composer to clear.
    public static func noticeAfterInputSent(_ notice: String?, shownFor: TimeInterval) -> String? {
        notice == inputNotSentNotice && shownFor >= inputNotSentNoticeHold ? nil : notice
    }

    /// How long "keys were not sent" stays whatever arrives (seconds). The next key that reached
    /// the Mac used to take it down at once: someone still typing lost a key and could never read
    /// that it happened (pair run L2, 2026-12-13: 1 of 50 keys dropped at a daemon restart, the
    /// notice gone with the following key). A loss nobody can read is a silent one. It still goes
    /// by itself after this when keys arrive (Aziz, 2026-12-12: it sat over a terminal that had
    /// been working for 6 minutes), and at once when the person dismisses it.
    public static let inputNotSentNoticeHold: TimeInterval = 8
    /// Said when the composer's message did not reach the Mac's terminal (its text is back in the composer).
    public static let composerSendNotSentNotice = "Your message was not sent."
}

/// One terminal on a Mac, as the phone sees it: bytes in, input out, resize and
/// the alternate screen flag. The link-backed session (`DaemonTerminalSession`,
/// the cmux-mobile-link-ffi `daemon` channel) is the real one; ``PendingTerminalSession``
/// stands in until it exists; the scripted mock exists only in DEBUG builds.
@MainActor
public protocol TerminalSession: AnyObject {
    /// The program running in the foreground, for the composer placeholder ("Send to zsh").
    var programName: String { get }
    /// Whether the program is on the alternate screen now.
    var isAlternateScreen: Bool { get }
    /// Starts delivering events. Called once by the screen; events arrive on the main actor.
    func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void)
    /// Bytes for the PTY (keys encoded by Ghostty, composer text, paste).
    func send(_ bytes: Data)
    /// Bytes that are no key the person typed, pressed or pasted: Ghostty's
    /// replies to terminal queries (cursor and device reports, focus,
    /// visibility and size reports), and the wheel and click reports of a
    /// scroll or a tap. A session that holds keys through an outage drops these
    /// instead, and never reports them as ``TerminalSessionEvent/inputNotSent(bytes:)``.
    func sendReply(_ bytes: Data)
    /// The composer's Send: `text` as one paste and Return, in one request to
    /// where the terminal runs, which brackets the paste by its own live
    /// DEC mode 2004 and writes Return right after it (a Mac daemon's
    /// `send {text, paste:true, submit:true}`). The phone's mirror may have
    /// lost mode 2004 in a replay, and its paste and its Return were two
    /// writes 60 ms apart: a draft could stay unsent in the program's prompt.
    /// Returns false when this session cannot (no Mac daemon, or one without
    /// `send-expect-agent-v1`): the screen then pastes through its mirror.
    /// `notSent` is called once, on the main actor, if the text is dropped,
    /// refused or answered with an error: the screen then gives it back.
    func sendPasteAndSubmit(_ text: String, notSent: @escaping @MainActor () -> Void) -> Bool
    /// The screen's grid in cells: what a TUI should draw (rows between the
    /// toolbar and the composer with the keyboard down).
    func resize(columns: Int, rows: Int)
    /// Stops delivering events.
    func stop()
    /// Rows of the remote screen this session mirrors (nil: a local session).
    var remoteRows: Int? { get }
    /// Columns of the remote screen (the Mac's PTY grid; nil: a local
    /// session, or not known yet). When they are not the phone's own, the
    /// screen renders them exactly and pans (`TerminalHostGridLayout`).
    var remoteColumns: Int? { get }
    /// Whether the session shows the Mac's terminal now. Read once when the
    /// screen is built; changes arrive as ``TerminalSessionEvent/connection(_:)``.
    var connectionState: TerminalConnectionState { get }
    /// The screen has more output waiting than it can take: stop delivering
    /// `.output` until it asks again (`false`). Sessions that cannot hold
    /// the program back ignore it.
    func setOutputPaused(_ paused: Bool)
    /// The terminal is on screen in the foreground app (true) or not:
    /// only then does this phone's size count on the Mac (a session on the
    /// Mac releases its size when told false and claims it again on true).
    /// Driven by ``TerminalSizeClaimer``. Sessions without a Mac ignore it.
    func setClaimsSize(_ claims: Bool)
    /// The person tapped or typed in the terminal: on a Mac terminal this
    /// view becomes the active device for the Mac's sizing policy (sessions
    /// rate-limit it themselves). Sessions without a Mac ignore it.
    func noteInteraction()
    /// The name of the device whose size the Mac's grid has now, when that
    /// is not this phone (the letterbox note). Nil when unknown.
    var hostGridOwnerName: String? { get }
    /// Whether ``clearHistory()`` clears the terminal where it runs (the Mac's daemon owns
    /// a Mac terminal's screen and scrollback). False: the screen sends Ctrl-L instead.
    var clearsHistory: Bool { get }
    /// Clear Screen and Scrollback where the terminal runs, so every view of it clears
    /// (the Mac's Cmd-K, `clear-history`). A full-screen app is left as it is.
    func clearHistory() async throws
    /// The reader scrolled up to the oldest row the screen holds: a session
    /// that attached with the latest screen first brings older rows (a Mac
    /// terminal, `attach-replay-history-rows-v1`). Called as often as the page
    /// scrolls there; the session decides. Others ignore it. Returns whether
    /// it asked (a mirror reset and a longer replay follow).
    @discardableResult
    func loadOlderHistory() -> Bool
    /// The same, from a screen that holds `rows` rows of history above the terminal's screen:
    /// the fetch brings rows older than those, however many the terminal wrote since the
    /// screen attached (rows counted from the terminal's end alone brought fewer older rows
    /// the longer it streamed, and none at 2,000 new rows).
    @discardableResult
    func loadOlderHistory(holding rows: Int) -> Bool
    /// The same, for a reader whose gesture has the page `more` rows above the oldest row held
    /// by the time a fetch asked now is in: the fetch brings at least that many.
    @discardableResult
    func loadOlderHistory(holding rows: Int, wanting more: Int) -> Bool
    /// Rows of the terminal's history older than the oldest row the screen holds (0: it holds
    /// the start of the history, or the session does not say). The oldest row held is the
    /// start of the history only at 0: above it, rows are still to be fetched.
    var historyRowsOmitted: Int { get }
    /// Rows of history above the terminal's screen that the last attach asked its replay to hold
    /// (nil: all of them, or the session does not say). With ``historyRowsOmitted`` above 0 the
    /// replay held that many: a screen that holds fewer after it could not keep them.
    var historyRowsAsked: Int? { get }
    /// Before the first attach: the screen will put a reader back on a row
    /// `rows` rows above the end (a tab back from the warm set,
    /// ``TerminalScrollPlace``), so a session that attaches with the latest
    /// screen first asks for at least that much history at once. Others ignore it.
    func requestHistoryRows(_ rows: Int)
    /// When this session last took a key to send (``TerminalOutputBurst/now()``), so the
    /// screen can show the key's echo without the burst hold. Nil: it does not say.
    var lastKeyAt: TimeInterval? { get }
}

extension TerminalSession {
    /// Sessions that never hold keys send a reply as they send keys.
    public func sendReply(_ bytes: Data) { send(bytes) }

    /// Sessions with no Mac daemon paste through the screen's mirror.
    public func sendPasteAndSubmit(_ text: String, notSent: @escaping @MainActor () -> Void) -> Bool { false }

    /// Rows of the remote screen this session mirrors, when it mirrors one
    /// (a terminal on the Mac). The screen then maps the remote primary
    /// screen onto the bottom of its taller surface (``TerminalRowShift``).
    public var remoteRows: Int? { nil }

    public var remoteColumns: Int? { nil }

    /// Sessions that do not report a connection are always attached.
    public var connectionState: TerminalConnectionState { .attached }

    public func setOutputPaused(_ paused: Bool) {}

    public func setClaimsSize(_ claims: Bool) {}

    public func noteInteraction() {}

    public var clearsHistory: Bool { false }

    public func clearHistory() async throws {}

    @discardableResult
    public func loadOlderHistory() -> Bool { false }

    @discardableResult
    public func loadOlderHistory(holding rows: Int) -> Bool { loadOlderHistory() }

    @discardableResult
    public func loadOlderHistory(holding rows: Int, wanting more: Int) -> Bool { loadOlderHistory(holding: rows) }

    public var historyRowsOmitted: Int { 0 }

    public var historyRowsAsked: Int? { nil }

    public func requestHistoryRows(_ rows: Int) {}

    public var hostGridOwnerName: String? { nil }

    public var lastKeyAt: TimeInterval? { nil }
}

/// Follows DEC private modes 47, 1047 and 1049 in a byte stream, across chunk
/// boundaries. Sessions that only see bytes use it to derive `alternateScreen`.
/// It also follows the input modes (``inputModeNumbers``), so a terminal that was
/// reset can be put back in the modes the stream set (``restoringBytes``).
public struct AlternateScreenDetector: Sendable {
    /// The DEC private modes that change what the terminal's keys, pastes and touches
    /// send: cursor keys (1), mouse tracking (1000, 1002, 1003), focus events (1004),
    /// mouse encodings (1005, 1006, 1015) and bracketed paste (2004).
    public static let inputModeNumbers: Set<Int> = [1, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 2004]

    public private(set) var isActive = false
    /// The ``inputModeNumbers`` the stream set and has not reset since.
    public private(set) var inputModes: Set<Int> = []
    private var pending: [UInt8] = []

    public init() {}

    /// A stream that is already on the alternate screen (`active`) when it starts.
    public init(active: Bool) {
        isActive = active
    }

    /// The bytes that put a reset terminal back in the modes the stream set: the
    /// alternate screen, then the input modes. Empty when it set none.
    public var restoringBytes: Data {
        var out = isActive ? "\u{1B}[?1049h" : ""
        for mode in inputModes.sorted() { out += "\u{1B}[?\(mode)h" }
        return Data(out.utf8)
    }

    /// Scans `bytes`; returns the new state when it changed in this chunk.
    public mutating func scan(_ bytes: Data) -> Bool? {
        let before = isActive
        var buffer = pending
        buffer.append(contentsOf: bytes)
        pending.removeAll(keepingCapacity: true)
        var index = 0
        while index < buffer.count {
            guard buffer[index] == 0x1B else { index += 1; continue }
            // ESC [ ? digits (; digits)* h|l
            var cursor = index + 1
            guard cursor < buffer.count else { pending = Array(buffer[index...]); break }
            guard buffer[cursor] == 0x5B else { index += 1; continue }
            cursor += 1
            guard cursor < buffer.count else { pending = Array(buffer[index...]); break }
            guard buffer[cursor] == 0x3F else { index += 1; continue }
            cursor += 1
            var params: [Int] = []
            var value = 0
            var hasDigit = false
            var complete = false
            while cursor < buffer.count, cursor - index < 32 {
                let byte = buffer[cursor]
                if byte >= 0x30, byte <= 0x39 {
                    value = value * 10 + Int(byte - 0x30)
                    hasDigit = true
                } else if byte == 0x3B {
                    params.append(value); value = 0; hasDigit = false
                } else {
                    if hasDigit { params.append(value) }
                    if byte == 0x68 || byte == 0x6C {
                        if params.contains(where: { $0 == 47 || $0 == 1047 || $0 == 1049 }) {
                            isActive = byte == 0x68
                        }
                        for mode in params where Self.inputModeNumbers.contains(mode) {
                            if byte == 0x68 { inputModes.insert(mode) } else { inputModes.remove(mode) }
                        }
                    }
                    complete = true
                    break
                }
                cursor += 1
            }
            if !complete, cursor >= buffer.count, cursor - index < 32 {
                pending = Array(buffer[index...])
                break
            }
            index = cursor + 1
        }
        return isActive == before ? nil : isActive
    }
}
