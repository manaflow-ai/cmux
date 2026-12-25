public import CmuxNextDaemon
public import Foundation

// The machine's nested types: attach attempts, phases, events and effects.
extension TerminalAttachMachine {
    /// An attach in flight: `link` is nil until the open completes, then the
    /// machine waits for that link's replay.
    public nonisolated struct Pending: Hashable, Sendable {
        /// Unique per open, so a late completion never matches a newer one.
        public var attempt: Int
        /// Consecutive attaches that have not reached `live`, this one included.
        public var failures: Int
        public var size: TerminalSizeReport?
        public var link: Link?
        /// Failed re-attaches before this attempt when it is a re-attach of
        /// a disconnected view; nil for the first attach and overflow.
        public var reconnects: Int?
        /// The open waits out a backoff first (`openAfterBackoff`): an event
        /// may cut it short.
        public var waitsBackoff = false

        public init(attempt: Int, failures: Int, size: TerminalSizeReport?, link: Link?, reconnects: Int? = nil) {
            self.attempt = attempt
            self.failures = failures
            self.size = size
            self.link = link
            self.reconnects = reconnects
        }
    }

    /// The claim, reports and outstanding grid echoes belong to one attachment only.
    /// The view's desired measurement stays with the machine across reconnects.
    nonisolated struct LinkGeometry: Sendable {
        var reported: TerminalSizeReport?
        var claimed = false
        private(set) var echoesDue: [CellSize] = []
        private(set) var announced: CellSize?
        private var ownership: Ownership?
        private var promotedBeforeSync = false

        init() {}

        mutating func sync(_ link: Link, _ report: TerminalSizeReport, showing: Bool) -> [Effect] {
            defer { promotedBeforeSync = false }
            guard claimed, reported?.grid == report.grid else { return claim(link, report) }
            // A replay or a newly shown view can match the PTY grid even though
            // the sizing state named another owner. Focus or input claims it back.
            if ownership == .elsewhere { claimed = false }
            // A claim or a changed report already carries the latest pixels.
            if (showing || promotedBeforeSync), reported == report, report.cellPixels != nil {
                return [.resendCellPixels(link)]
            }
            return reportCells(link, report)
        }

        /// A passive measurement does not claim the terminal or wait for an echo.
        mutating func reportCells(_ link: Link, _ report: TerminalSizeReport) -> [Effect] {
            guard reported != report else { return [] }
            reported = report
            return [.report(link, report)]
        }

        mutating func claim(_ link: Link, _ report: TerminalSizeReport) -> [Effect] {
            claimed = true
            reported = report
            let size = report.grid
            if size != announced || !echoesDue.isEmpty { echoesDue = Array((echoesDue + [size]).suffix(8)) }
            return [.claim(link, report)]
        }

        /// Include the pending attach's grid so a matching replay never waits for a new echo.
        mutating func announce(_ size: CellSize) {
            announced = size
            if let mine = echoesDue.firstIndex(of: size) { echoesDue.removeFirst(mine + 1); return }
            if claimed, size != reported?.grid { loseClaim() }
        }

        mutating func ownershipChanged(_ link: Link, _ next: Ownership, active: Bool) -> [Effect] {
            let previous = ownership
            guard previous != next else { return [] }
            ownership = next
            guard active else {
                promotedBeforeSync = previous != nil && next == .sole
                return []
            }
            if next == .elsewhere {
                loseClaim()
                return []
            }
            // A report can itself publish a size state. Only the transition into sole
            // ownership needs a resend, and the attach already sent the initial report.
            guard next == .sole, let reported else { return [] }
            claimed = true
            guard previous != nil, reported.cellPixels != nil else { return [] }
            return [.resendCellPixels(link)]
        }

        private mutating func loseClaim() {
            claimed = false
            echoesDue = []
        }
    }

    public typealias DisconnectReason = TerminalDisconnectReason
    public typealias LinkStatus = TerminalLinkStatus

    public nonisolated struct Disconnected: Hashable, Sendable {
        public var reason: DisconnectReason
        /// Re-attaches that failed since the view disconnected.
        public var failedReconnects: Int
    }

    public nonisolated enum Phase: Hashable, Sendable {
        case detached
        case attaching(Pending)
        case live(Link)
        case reattaching(Pending)
        case disconnected(Disconnected)
        /// The terminal's process ended: the last screen stays, no re-attach.
        case exited
        /// The daemon refused the attach because the terminal no longer exists (`.openRefused`): the last
        /// screen stays, and the view re-attaches neither by itself nor on a key, a click, focus or being shown.
        case gone
        case closed
    }

    /// Only a sole owner can supply the pixel scale for both axes.
    public nonisolated enum Ownership: String, Hashable, Sendable {
        case elsewhere, shared, sole
    }

    public nonisolated enum Event: Hashable, Sendable {
        case start
        /// The open for `attempt` returned `link`.
        case opened(Link, attempt: Int)
        /// The open for `attempt` failed.
        case openFailed(attempt: Int)
        /// The daemon answered the open for `attempt`: the terminal no longer exists (`surface.not_found`).
        /// Unlike `openFailed` the answer is definite, so the view does not ask again.
        case openRefused(attempt: Int)
        /// `link`'s replay reached the consumer.
        case replayDelivered(Link)
        /// `link` proved it holds after its replay: the view took ``TerminalAttachMachine/sustainedOutputBytes``
        /// of output, or the daemon's idle screen digest reached it. Drops of earlier links no longer
        /// slow a re-attach or use up the overflow budget.
        case sustained(Link)
        /// Encoded user input from the surface.
        case input(Data)
        /// The view's settled grid and cell measurement.
        case resize(TerminalSizeReport)
        /// The surface started or stopped rendering (SurfaceLedger).
        case visibility(Bool)
        /// The surface gained keyboard focus.
        case focused
        /// Take over (the "Sized for" chip): this view claims the grid even when it believes it
        /// already holds it (a claim that did not win leaves `claimed` set). `setLatest`: the
        /// policy picks by size, so the terminal's policy becomes last active first.
        case takeOver(setLatest: Bool)
        /// `link`'s stream announced the PTY grid (a daemon `resized`).
        case gridAnnounced(Link, CellSize)
        /// Shared sizing can change the owner without changing either grid dimension.
        case ownership(Link, Ownership)
        /// `link`'s stream ended.
        case ended(Link, TerminalChannelCloseReason)
        /// The terminal or the daemon connection is back (App observation):
        /// a disconnected view re-attaches.
        case reconnect
        /// The daemon reports the terminal's process ended.
        case processExited
        /// The daemon reports the terminal running again after it reported it
        /// dead (a transient report while its host was re-adopted, or a
        /// restart in place). An exited view re-attaches.
        case processRevived
        /// The tab closed or the view was dropped.
        case close
    }

    public nonisolated enum Effect: Hashable, Sendable {
        /// Open a new attachment at `size`; report `.opened`, `.openFailed` or `.openRefused`.
        /// An open is never abandoned mid-handshake: when the machine moved
        /// on, the link it returns is detached at once, with its lease, so
        /// the daemon frees the view attachment explicitly.
        case open(attempt: Int, size: TerminalSizeReport?)
        /// Like `open`, after the capped backoff for `failedReconnects`
        /// failed re-attaches in a row.
        case openAfterBackoff(attempt: Int, size: TerminalSizeReport?, failedReconnects: Int)
        case send(Link, Data)
        /// Report `size` on `link`, then claim canonical geometry.
        case claim(Link, TerminalSizeReport)
        /// Update only the cell measurement without claiming geometry or waiting for an echo.
        case report(Link, TerminalSizeReport)
        /// The new sole owner's previous report may have been passive.
        case resendCellPixels(Link)
        /// Take over on `link`: optionally set the terminal's policy to last active, then report
        /// `size` and claim.
        case takeOver(Link, TerminalSizeReport, setLatest: Bool)
        /// The view hid: it keeps its lease, viewport and claim and stops counting toward the grid.
        case hide(Link)
        /// The view hid on `link` shows again: it counts toward the grid again.
        case unhide(Link)
        case detach(Link)
        /// Show `LinkStatus` in the view.
        case status(LinkStatus)
        /// End the consumer's stream.
        case finish
    }
}

extension TerminalAttachMachine.Event {
    /// An open that ended with no link, as the input journal names it (`openFailed`, `openRefused`), and its
    /// attempt; nil for every other event.
    public nonisolated var openEnd: (name: String, attempt: Int)? {
        switch self {
        case .openFailed(let attempt): ("openFailed", attempt)
        case .openRefused(let attempt): ("openRefused", attempt)
        default: nil
        }
    }
}

// Reads of the machine's phase.
extension TerminalAttachMachine {
    /// The link input goes to right now, if any.
    public nonisolated var liveLink: Link? {
        if case .live(let link) = phase { return link }
        return nil
    }

    public nonisolated var isClosed: Bool { phase == .closed }

    /// The attach in flight, if any.
    nonisolated var pendingAttach: Pending? {
        switch phase {
        case .attaching(let pending), .reattaching(let pending): pending
        default: nil
        }
    }
}

// The machine's limits.
nonisolated extension TerminalAttachMachine {
    /// Consecutive attaches that may fail to reach `live`, or live links that may fall behind
    /// before they prove healthy, before giving up.
    public static var maxAttempts: Int { 8 }
    /// Output a live link carries past its replay before it counts as holding (``Event/sustained(_:)``):
    /// twice the daemon's 8 MiB mailbox for a lagging view, so a view that falls behind and
    /// re-attaches over and over never proves healthy on the output it reads between overflows.
    /// Bytes, not time: no timer decides it.
    public static var sustainedOutputBytes: Int { 16 << 20 }
    /// Input held while attaching. Beyond it new input is dropped and counted.
    public static var maxQueuedInputBytes: Int { 4 << 20 }
    /// Self-started re-attaches in a row (about 90 s with the App's backoff)
    /// before the view, still retrying, offers Retry: its status says the
    /// attach failed and that a click or key re-attaches now.
    public static var quietReconnects: Int { 8 }
    /// The backoff step a restored view that has not gone live yet waits at
    /// most (2 s with the App's backoff): it says "Restoring…", and only its
    /// own retry or an event (a key, focus, the connection back) wakes it, so
    /// it must not wait 30 s for an attach that would now work (#23029).
    public static var restoreBackoffCap: Int { 3 }
    /// ``quietReconnects`` for that view: about the same 90 s at its shorter backoff. Past it the
    /// view offers Retry and backs off as any other, so a daemon that never answers is not asked
    /// every 2 s for good.
    public static var quietRestoreReconnects: Int { 45 }
}

extension TerminalAttachMachine.Phase {
    /// Stable phase name for the input journal, its replay and diagnostics.
    public nonisolated var journalName: String {
        switch self {
        case .detached: "detached"
        case .attaching(let pending): pending.link == nil ? "attaching" : "attaching:linked"
        case .live: "live"
        case .reattaching(let pending): pending.link == nil ? "reattaching" : "reattaching:linked"
        case .disconnected(let disconnected): "disconnected:\(disconnected.reason)"
        case .exited: "exited"
        case .gone: "gone"
        case .closed: "closed"
        }
    }
}
