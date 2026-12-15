import CmuxNextWakeups
import Foundation
import OSLog

/// One line per chat open in every build, Release included, so a NIGHTLY says how long its chats
/// take to load and which never do (Leo, 2026-11-28: "anyways it mostly just doesnt load"). The
/// chat-open trace (`debug.chat_open_trace`) is bench and debug only; this is its Release floor.
///
/// An open starts where the pane's loading state begins (a page made for the tab, or a prewarmed
/// page adopting the chat) and ends at the page's first paint. Read them on the Mac:
///
///     log show --last 1h --style compact --predicate 'subsystem == "com.cmuxterm.app.next" AND category == "chat-open"'
///
/// `painted ms=N` is one open's time to content; `not loaded in 10s` is an open still covered at
/// 10 s, with the last step it reached (none: the page never answered its handshake; handshake: its
/// acpmux client never connected; connected: acpmux never answered the chat's read). `seen` says
/// whether the pane was on screen when the line was written, and `session=none` marks a page with
/// no chat yet (a New Tab page or a parked spare): Leo's opens are `seen=true` with a session. The
/// first NIGHTLY read (air-blue, 2026-11-29) had 10 of its 11 lines from such pages, its one
/// `not loaded` among them, so a count over every line said nothing about the chats he opened.
/// `launch_ms` is how long after the app's process started the open began (`unknown` when the
/// kernel would not say): the 11-30 read had every open cold and painted in 6.4 s, all within
/// moments, so a relaunch's restored tabs and the chats he opens later are told apart by it.
public struct AgentPaneOpenTiming: Sendable {
    public static let notLoadedAfter: Duration = .seconds(10)
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chat-open")

    public let started: ContinuousClock.Instant
    public let kind: Kind
    /// Milliseconds from the app process's start to this open's start; nil when unread.
    public let launchMs: Int?
    public private(set) var reportedNotLoaded = false

    public enum Kind: String, Sendable {
        /// A page made for this tab: it loads, handshakes, connects and reads the chat.
        case cold
        /// A connected New Tab page adopting the chat (a sidebar open).
        case adopt
        /// A New Tab spare handed to a tab before it painted (``AgentPaneView/handOutOpenTiming()``).
        case spare
    }

    /// An open now, its launch time read from the process start. (A public default argument can't call
    /// `msSinceProcessStart`: it reads Foundation and the process table, which this module imports internally.)
    public init(kind: Kind, started: ContinuousClock.Instant = .now) {
        self.init(kind: kind, started: started, launchMs: Self.msSinceProcessStart())
    }

    public init(kind: Kind, started: ContinuousClock.Instant = .now, launchMs: Int?) {
        self.kind = kind
        self.started = started
        self.launchMs = launchMs
    }

    /// Milliseconds since this process started (`kinfo_proc.p_starttime`, one sysctl per open), by the
    /// wall clock; nil when the start is unread.
    static func msSinceProcessStart(now: Date = Date(),
                                    startUs: UInt64? = EventSourceProcesses.startTime(getpid())) -> Int? {
        guard let startUs else { return nil }
        let nowUs = now.timeIntervalSince1970 * 1_000_000
        guard nowUs >= Double(startUs) else { return 0 }
        // Rounded: a Double of microseconds since 1970 is not exact, and truncating read 6.4 s as 6399 ms (46bb7cf4).
        return Int(((nowUs - Double(startUs)) / 1000).rounded())
    }

    private var launchField: String { launchMs.map(String.init) ?? "unknown" }

    public func elapsedMs(at now: ContinuousClock.Instant = .now) -> Int {
        let d = now - started
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// The furthest step an open reached: the last of `waits`, or none.
    public static func lastStep(_ waits: AgentPaneOpenWaits) -> String {
        waits.steps.last?.rawValue ?? "none"
    }

    /// The outcome is a paint only when the page reported one. A timeout can reveal the pane first.
    public func completionLine(ms: Int, waits: AgentPaneOpenWaits, keptTail: Bool, engine: String, session: String?,
                               seen: Bool, pageReportedPaint: Bool) -> String {
        let outcome = pageReportedPaint ? "painted" : "revealed without paint report"
        return "chat-open \(outcome) ms=\(ms) kind=\(kind.rawValue) steps=\(waits.steps.map(\.rawValue).joined(separator: ",")) "
            + "kept_tail=\(keptTail) late=\(reportedNotLoaded) engine=\(engine) session=\(session ?? "none") seen=\(seen) "
            + "launch_ms=\(launchField)"
    }

    /// The 10 s line's text (tested).
    public func notLoadedLine(waits: AgentPaneOpenWaits, handshake: Bool, documentDrew: Bool?, engine: String, session: String?,
                              seen: Bool, newTabHeld: Bool = false) -> String {
        "chat-open not loaded in 10s kind=\(kind.rawValue) last_step=\(Self.lastStep(waits)) handshake=\(handshake) "
            + "document_drew=\(documentDrew.map(String.init) ?? "unknown") engine=\(engine) session=\(session ?? "none") seen=\(seen) "
            + "newtab_held=\(newTabHeld) launch_ms=\(launchField)"
    }

    mutating func markReportedNotLoaded() { reportedNotLoaded = true }
}

extension AgentPaneView {
    /// Starts this pane's open record where its loading state begins; a pane already drawn starts none.
    func beginOpenTiming(kind: AgentPaneOpenTiming.Kind) {
        guard !model.hasPainted else { return }
        loadingView.openTiming = AgentPaneOpenTiming(kind: kind)
        loadingView.openTimingTimer.schedule(after: AgentPaneOpenTiming.notLoadedAfter) { @MainActor [weak self] in
            self?.reportOpenNotLoaded()
        }
    }

    private func reportOpenNotLoaded() {
        guard var timing = loadingView.openTiming, !model.hasPainted else { return }
        let line = timing.notLoadedLine(waits: model.openWaits, handshake: model.hasHandshake,
                                        documentDrew: page.map(\.hasPainted), engine: engineName, session: model.sessionId,
                                        seen: loadingView.paneIsSeen, newTabHeld: model.newTabPaintHeld)
        AgentPaneOpenTiming.logger.error("\(line, privacy: .public)")
        timing.markReportedNotLoaded()
        loadingView.openTiming = timing
    }

    /// A page made for the New Tab spare pool, or returned to it: parked off screen, it is no open until
    /// a tab takes it. Its 10 s line counted every spare that had not drawn while parked (a window out of
    /// sight, the person away) as a chat that never loaded: `last_step=connected`, no late paint, as the
    /// adopt that takes it starts its own record. Leo's NIGHTLY read 9 of 27 opens so (2026-11-30).
    public func parkOpenTiming() {
        loadingView.openTimingTimer.cancel()
        loadingView.openTiming = nil
    }

    /// The pool handed this spare to a tab: an open from here, when it has not painted yet. An adopt
    /// that follows (``adoptSession(_:tab:revealTurn:place:moved:)``) starts its own in its place.
    public func handOutOpenTiming() { beginOpenTiming(kind: .spare) }

    /// Ends the open record when the loading cover leaves.
    func endOpenTiming() {
        loadingView.openTimingTimer.cancel()
        guard let timing = loadingView.openTiming else { return }
        loadingView.openTiming = nil
        let line = timing.completionLine(ms: timing.elapsedMs(), waits: model.openWaits, keptTail: model.paintedFromKeptTail,
                                         engine: engineName, session: model.sessionId, seen: loadingView.paneIsSeen,
                                         pageReportedPaint: model.pageReportedPaint)
        AgentPaneOpenTiming.logger.notice("\(line, privacy: .public)")
    }
}
