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
public struct AgentPaneOpenTiming: Sendable {
    public static let notLoadedAfter: Duration = .seconds(10)
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chat-open")

    public let started: ContinuousClock.Instant
    public let kind: Kind
    public private(set) var reportedNotLoaded = false

    public enum Kind: String, Sendable {
        /// A page made for this tab: it loads, handshakes, connects and reads the chat.
        case cold
        /// A connected New Tab page adopting the chat (a sidebar open).
        case adopt
    }

    public init(kind: Kind, started: ContinuousClock.Instant = .now) {
        self.kind = kind
        self.started = started
    }

    public func elapsedMs(at now: ContinuousClock.Instant = .now) -> Int {
        let d = now - started
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// The furthest step an open reached: the last of `waits`, or none.
    public static func lastStep(_ waits: AgentPaneOpenWaits) -> String {
        waits.steps.last?.rawValue ?? "none"
    }

    /// The painted line's text (tested).
    public func paintedLine(ms: Int, waits: AgentPaneOpenWaits, keptTail: Bool, engine: String, session: String?,
                           seen: Bool) -> String {
        "chat-open painted ms=\(ms) kind=\(kind.rawValue) steps=\(waits.steps.map(\.rawValue).joined(separator: ",")) "
            + "kept_tail=\(keptTail) late=\(reportedNotLoaded) engine=\(engine) session=\(session ?? "none") seen=\(seen)"
    }

    /// The 10 s line's text (tested).
    public func notLoadedLine(waits: AgentPaneOpenWaits, handshake: Bool, documentDrew: Bool?, engine: String, session: String?,
                              seen: Bool) -> String {
        "chat-open not loaded in 10s kind=\(kind.rawValue) last_step=\(Self.lastStep(waits)) handshake=\(handshake) "
            + "document_drew=\(documentDrew.map(String.init) ?? "unknown") engine=\(engine) session=\(session ?? "none") seen=\(seen)"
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
                                        seen: loadingView.paneIsSeen)
        AgentPaneOpenTiming.logger.error("\(line, privacy: .public)")
        timing.markReportedNotLoaded()
        loadingView.openTiming = timing
    }

    /// Ends the open record at the page's first paint.
    func endOpenTiming() {
        loadingView.openTimingTimer.cancel()
        guard let timing = loadingView.openTiming else { return }
        loadingView.openTiming = nil
        let line = timing.paintedLine(ms: timing.elapsedMs(), waits: model.openWaits, keptTail: model.paintedFromKeptTail,
                                      engine: engineName, session: model.sessionId, seen: loadingView.paneIsSeen)
        AgentPaneOpenTiming.logger.notice("\(line, privacy: .public)")
    }
}
