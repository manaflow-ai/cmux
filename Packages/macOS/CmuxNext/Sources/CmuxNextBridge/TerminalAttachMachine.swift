public import CmuxNextDaemon
public import Foundation

/// The lifecycle of one terminal view's daemon attachment, as one pure state
/// machine (plans/cmux-next/state-audit.md T3-T5).
///
/// ```
/// detached ─start─▶ attaching ─opened─▶ attaching(link) ─replay─▶ live
///                        ▲                                          │
///                        └──────── reattaching ◀── overflow ────────┘
/// stream ended / attach failed ─▶ disconnected ─event or retry─▶ reattaching
/// any ─processExited─▶ exited        any ─close─▶ closed
/// exited ─processRevived─▶ reattaching
/// attaching / reattaching ─attach refused: no such terminal─▶ gone
/// ```
///
/// A view is never closed because its stream ended or an attach failed: it
/// is `disconnected`, keeps its last screen, and re-attaches. A visible view
/// retries by itself (cx-wwtam), each re-attach after the capped backoff
/// (`openAfterBackoff`), for as long as it stays visible, so a terminal whose
/// daemon answers late or refused its connection for a while comes back with
/// no user input. While hidden it re-attaches on the next event that can make
/// an attach work (shown again, a key press, a click or focus, the terminal
/// or the connection back). After ``quietReconnects`` self-started ones the
/// view keeps retrying but says the attach failed, so Retry shows (and a
/// restored view stops saying `restoring`). One re-attach at a time. Until a view first went
/// live its status is `restoring` (when it was created as a restore) while it
/// attaches or retries, and its backoff stays short (``restoreBackoffCap``), so it comes
/// back with no input soon after the daemon answers (#23029). An event that comes while an
/// attach is in flight is kept: if that attach fails, the next one opens at once. A terminal whose
/// process ended is `exited` and never re-attaches on a view event; only the
/// daemon reporting the terminal running again (`processRevived`) re-attaches
/// it, because a dead report can be transient (R41). A terminal the daemon says no longer exists
/// (`openRefused`) is `gone`: no view event re-attaches it, only the App's `reconnect` or `processRevived`.
///
/// Rules the reducer enforces, whatever order events arrive in:
/// - Input typed before the replay (first attach or reattach) is queued and
///   sent once, in order, right after the replay. Input never goes to a link
///   that has not delivered its replay or that has ended.
/// - Grid reports before the replay are coalesced: only the latest size is
///   sent, after the replay, followed by the geometry claim when visible.
/// - Every link that was opened is detached exactly once: on overflow, on
///   close, or when its open completes after the machine moved on.
/// - Geometry follows the latest active client: the most recently active
///   client holds it. A visible view claims when it is shown, on every
///   settled resize, and, after the stream announced a grid other than the
///   one it reported (another client sized the terminal), on its next key
///   press or focus. A hidden view never claims.
///
/// `Link` identifies an open attachment; the driver owns the real object.
/// Effects must be applied in the order returned, and batches in the order
/// the reducer produced them (``TerminalAttachDriver`` does both).
public nonisolated struct TerminalAttachMachine<Link: Hashable & Sendable>: Sendable {
    public internal(set) var phase: Phase = .detached
    public internal(set) var queuedInput: [Data] = []
    public internal(set) var queuedInputBytes = 0
    /// Input dropped: over the queue cap, or typed after the attachment ended for good.
    public internal(set) var droppedInputBytes = 0
    /// Latest settled grid (coalesced).
    public internal(set) var desiredSize: CellSize?
    public internal(set) var visible: Bool
    /// Size last reported on the live link (nil after a release or a new link).
    public internal(set) var reportedSize: CellSize?
    /// True while this view believes it holds geometry: it claimed, and the
    /// stream has not announced another client's grid since.
    public internal(set) var claimed = false
    /// The link this view hid on (`.hide`); showing the view again un-hides it there.
    internal var hiddenOn: Link?
    /// This view's claims the stream has not echoed yet, oldest first (a live resize claims every frame).
    public internal(set) var echoesDue: [CellSize] = []
    /// The grid the stream last announced on the live link: a claim of it changes nothing, so the
    /// stream echoes nothing and no echo is due (a stale one held the next drag's grids).
    public internal(set) var announcedSize: CellSize?
    /// Last status the view was told (it starts connected: nothing shown).
    public internal(set) var status: LinkStatus = .connected
    /// The process ended while an attach was pending: its replay (the last
    /// screen) still lands, then the view is exited.
    public internal(set) var exitAfterReplay = false
    /// A replay reached this view at least once.
    public internal(set) var wentLive = false
    /// Re-attaches the view started by itself since the last event.
    public internal(set) var autoReconnects = 0
    /// Why the view last disconnected (the status of a re-attach an event cuts short).
    internal var lastDisconnect: DisconnectReason = .attachFailed
    /// An event that re-attaches (the connection back, a key, focus) came while an attach was
    /// in flight: if that attach fails, the next one opens at once instead of after the backoff.
    internal var reattachRequested = false
    internal let initialSize: CellSize?
    internal let claimsOnAttach: Bool
    internal let untilLive: LinkStatus? // what the view says until its first replay: `restoring`, `starting` or nothing
    internal var lastAttempt = 0

    /// `restoring`/`creating`: status until first replay. `targetSize`: when visible, seeds `desiredSize`.
    public init(initialSize: CellSize?, targetSize: CellSize? = nil, visible: Bool = true, restoring: Bool = false, creating: Bool = false, claimsOnAttach: Bool = false) {
        self.initialSize = initialSize; self.visible = visible; self.claimsOnAttach = claimsOnAttach
        if visible, let targetSize { self.desiredSize = targetSize }
        untilLive = creating ? .starting : restoring ? .restoring : nil
    }

    /// Moves the input queued while attaching out of this view, uncounted as dropped: a view that
    /// is replaced before it went live (its daemon answered with a new generation at launch) hands
    /// the keys typed meanwhile to its replacement instead of losing them (the launch-TTI round 2).
    /// A live view has nothing queued.
    public mutating func takeQueuedInput() -> [Data] {
        defer { queuedInput = []; queuedInputBytes = 0 }
        return queuedInput
    }

    /// The link input goes to right now, if any.
    public var liveLink: Link? {
        if case .live(let link) = phase { return link }
        return nil
    }

    public var isClosed: Bool { phase == .closed }

    public mutating func reduce(_ event: Event) -> [Effect] {
        switch event {
        case .start: start()
        case .opened(let link, let attempt): opened(link, attempt: attempt)
        case .openFailed(let attempt): openFailed(attempt: attempt)
        case .openRefused(let attempt): openRefused(attempt: attempt)
        case .replayDelivered(let link): replayDelivered(link)
        case .input(let data): input(data)
        case .resize(let size): resize(size)
        case .visibility(let visible): setVisible(visible)
        case .focused: focused()
        case .takeOver(let setLatest): takeOver(setLatest: setLatest)
        case .gridAnnounced(let link, let size): gridAnnounced(link, size: size)
        case .ended(let link, let reason): ended(link, reason: reason)
        case .reconnect: reconnectByApp()
        case .processExited: processExited()
        case .processRevived: processRevived()
        case .close: close()
        }
    }
}
