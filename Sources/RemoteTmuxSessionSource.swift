import CmuxRemoteSession
import Foundation

/// The per-session control callbacks a ``RemoteTmuxSessionMirror`` registers.
///
/// Bundled into a value type because protocol requirements can't carry default
/// parameter values: every closure defaults to `nil`, so a call site names only the
/// events it cares about, exactly as the labeled `addObserver` form does.
@MainActor
struct RemoteTmuxSessionObservers {
    var onPaneOutput: ((_ paneId: Int, _ data: Data) -> Void)?
    /// An authoritative pane snapshot and the live output ordered after it. Delivered separately from
    /// `onPaneOutput` because the consumer has to hold it until its surface grid can accept it. A
    /// consumer that never receives this renders only the live stream, so a pane it mounted
    /// mid-session — or re-mounted after a reconnect — stays blank until something happens to
    /// redraw it.
    var onPaneSeed: ((_ paneId: Int, _ seed: RemoteTmuxPaneSeed) -> Void)?
    var onPaneCwd: ((_ paneId: Int, _ path: String) -> Void)?
    var onPaneReflow: ((_ paneId: Int, _ noReflow: Bool) -> Void)?
    /// One pane's deliberate tmux title changed; read the new value from `paneTitleMetadataByPane`.
    var onPaneTitleChanged: ((_ paneId: Int) -> Void)?
    var onActivePaneChanged: ((_ windowId: Int, _ paneId: Int) -> Void)?
    var onSessionChanged: ((_ oldName: String, _ newName: String) -> Void)?
    var onPaneAgent: ((_ paneId: Int, _ rawValue: String) -> Void)?
    var onTopologyChanged: (() -> Void)?
    /// Fires after reconnect attach drainage and reseeding, when observers may
    /// safely schedule commands against fresh topology.
    var onReconnectReady: (() -> Void)?
    var onExit: (() -> Void)?
    var onConnectionStateChanged: ((RemoteTmuxConnectionState) -> Void)?
    /// Fires when a reconnect stopped because the host wants interactive authentication the
    /// pipe-backed reconnect cannot service. The payload is the `ssh` argv to run under a tty.
    ///
    /// Returns `true` only when a login was actually presented: returning `true` merely for being
    /// subscribed suppresses the caller's retry fallback and strands the host.
    var onAuthRequired: ((_ sshArgv: [String]) -> Bool)?

    /// Every member is required at the call site on purpose.
    ///
    /// With defaults, a member added here silently became `nil` at every existing construction and
    /// went nowhere — which is exactly how `onPaneSeed` reached no one and `onReconnectReady` was
    /// declared and forwarded by nobody. Requiring each one turns "someone added an event" into a
    /// compile error at the places that have to decide about it. Whether the channel then forwards,
    /// scopes, or deliberately drops it is checked by the disposition table in
    /// `RemoteTmuxMultiplexFuzzTests`.
    init(
        onPaneOutput: ((_ paneId: Int, _ data: Data) -> Void)?,
        onPaneSeed: ((_ paneId: Int, _ seed: RemoteTmuxPaneSeed) -> Void)?,
        onPaneCwd: ((_ paneId: Int, _ path: String) -> Void)?,
        onPaneReflow: ((_ paneId: Int, _ noReflow: Bool) -> Void)?,
        onPaneTitleChanged: ((_ paneId: Int) -> Void)?,
        onActivePaneChanged: ((_ windowId: Int, _ paneId: Int) -> Void)?,
        onSessionChanged: ((_ oldName: String, _ newName: String) -> Void)?,
        onPaneAgent: ((_ paneId: Int, _ rawValue: String) -> Void)?,
        onTopologyChanged: (() -> Void)?,
        onReconnectReady: (() -> Void)?,
        onExit: (() -> Void)?,
        onConnectionStateChanged: ((RemoteTmuxConnectionState) -> Void)?,
        onAuthRequired: ((_ sshArgv: [String]) -> Bool)?
    ) {
        self.onPaneOutput = onPaneOutput
        self.onPaneSeed = onPaneSeed
        self.onPaneCwd = onPaneCwd
        self.onPaneReflow = onPaneReflow
        self.onPaneTitleChanged = onPaneTitleChanged
        self.onActivePaneChanged = onActivePaneChanged
        self.onSessionChanged = onSessionChanged
        self.onPaneAgent = onPaneAgent
        self.onTopologyChanged = onTopologyChanged
        self.onReconnectReady = onReconnectReady
        self.onExit = onExit
        self.onConnectionStateChanged = onConnectionStateChanged
        self.onAuthRequired = onAuthRequired
    }
}

/// The per-session view a ``RemoteTmuxSessionMirror`` (and its child window mirrors)
/// consumes from its control stream: the session's window/pane topology, live output,
/// and the command surface the mirror issues.
///
/// The GA per-session ``RemoteTmuxControlConnection`` conforms directly — one
/// connection is one session, so the source *is* the connection. The multiplexed
/// transport supplies one ``RemoteTmuxSessionChannel`` per session over a single
/// shared stream, so the mirror renders a session identically whether it owns its
/// connection or shares one.
@MainActor
protocol RemoteTmuxSessionSource: AnyObject {
    /// Live transport state (host-global under a shared connection).
    var connectionState: RemoteTmuxConnectionState { get }
    /// Notes a diagnostic event against this session.
    ///
    /// This appends to the transport's diagnostic ring, the buffer `remote.tmux.state` reads back.
    /// Consumer-side events belong in the same ordered buffer as the transport's own, because
    /// reading a seed failure means following one pane across the boundary between them, and a
    /// separate consumer log would lose the interleaving that shows which side gave up first.
    ///
    /// The ring behind it is host-global when one stream carries several sessions, so an
    /// implementation that shares a stream scopes the text to its own session — otherwise two
    /// sessions' pane events are indistinguishable in the same ring.
    func record(_ event: String)
    /// `true` once the session has permanently ended.
    var exited: Bool { get }
    /// The tmux session id (`$N`), stable across renames, once known.
    var sessionId: Int? { get }
    /// This session's windows, keyed by tmux window id.
    var windowsByID: [Int: RemoteTmuxWindow] { get }
    /// This session's window ids in tmux index order.
    var windowOrder: [Int] { get }
    /// The active pane per window for this session.
    var activePaneByWindow: [Int: Int] { get }
    /// Cached foreground state per pane (drives close-confirmation / activity).
    var paneForegroundStates: [Int: RemoteTmuxPaneForegroundState] { get }
    /// Hook status scoped to this session, including values received before attachment.
    var paneAgentStatuses: [Int: RemoteTmuxAgentStatus] { get }
    /// Pane identities whose ownership is temporarily undecidable after their
    /// source window closes, retained until `list-windows` supplies a snapshot.
    var paneIDsRetainedUntilWindowList: Set<Int> { get }
    /// Layouts awaiting authoritative pane rectangles before publication.
    var pendingLayouts: [Int: RemoteTmuxPendingLayout] { get }
    /// The published window id owning each pane (topology-publication index).
    var publishedWindowIdByPane: [Int: Int] { get }
    /// Per-pane header-strip labels (expanded `pane-border-format`, styles stripped).
    var paneHeaderLabels: [Int: String] { get }
    /// Raw pane titles plus tmux's host defaults, per pane.
    var paneTitleMetadataByPane: [Int: RemoteTmuxPaneTitleMetadata] { get }
    /// Where each window places its pane title row (`pane-border-status`); a
    /// consumer wanting only "is a top row visible" derives `== .top` at the edge.
    var windowTitleRowPlacements: [Int: RemoteTmuxPaneTitleRowPlacement] { get }
    /// The last size requested per window (the sizing claim/no-op check).
    var lastWindowSizes: [Int: (Int, Int)] { get }
    /// `true` while a window's resize has a layout in flight to publication.
    func hasPendingLayout(windowId: Int) -> Bool
    /// One window of this session, without building ``windowsByID``.
    ///
    /// The dictionary properties above may be computed per read (a channel filters the
    /// shared stream's maps to its own session), so a mirror rebuild that reads them once
    /// per window copies the session's maps once per window. Per-window and per-pane reads
    /// go through these lookups instead.
    func window(id: Int) -> RemoteTmuxWindow?
    /// One window's active pane, without building ``activePaneByWindow``.
    func activePane(windowId: Int) -> Int?
    /// One pane's header label, without building ``paneHeaderLabels``.
    func paneHeaderLabel(paneId: Int) -> String?
    /// One pane's title metadata, without building ``paneTitleMetadataByPane``.
    func paneTitleMetadata(paneId: Int) -> RemoteTmuxPaneTitleMetadata?
    /// One window's title-row placement, without building ``windowTitleRowPlacements``.
    func titleRowPlacement(windowId: Int) -> RemoteTmuxPaneTitleRowPlacement?

    /// Registers the mirror's callbacks; returns a token for `removeObserver`.
    func addObserver(_ observers: RemoteTmuxSessionObservers) -> UUID
    func removeObserver(_ token: UUID)

    /// Releases this mirror's hold on its transport (observer slots, cached process
    /// ownership). This never touches sibling sessions that share the same transport.
    /// Resumes a stream parked waiting for the user to authenticate.
    ///
    /// On the protocol because a login unblocks whatever carries the session, and for a
    /// multiplexed host that is the shared view stream rather than this session's own. Resolving
    /// this by downcasting to the concrete connection at the call site would have left multiplexed
    /// hosts silently never resuming after a successful login.
    ///
    /// A no-op unless the stream is actually parked, so it cannot disturb a healthy one.
    func resumeAfterInteractiveAuth()

    func releaseMirror()
    /// Ends the remote session (`kill == true`) or just this mirror's attachment
    /// (`kill == false`) using only channels the concrete transport itself can use.
    /// The controller owns workspace orchestration; the source owns transport action.
    func endSession(kill: Bool)

    /// Sends a raw tmux control command targeting this session's server-global ids.
    @discardableResult func send(_ command: String) -> Bool
    /// Sends a command and fires `completion` exactly once with its block result,
    /// so a state machine can anchor on the resolution instead of a timer.
    @discardableResult func sendTracked(_ command: String, completion: @escaping (Bool) -> Void) -> Bool
    /// Replaces a pane's visible screen from a fresh capture (home+clear+rows),
    /// used to repaint after a resize the terminal didn't reflow. Returns the id of
    /// the pane-seed transaction the repaint runs under, or nil when no transaction
    /// started — the repaint coalesced into one already in flight, or the transport
    /// refused it.
    @discardableResult
    func repaintPaneVisibleScreen(paneId: Int) -> UUID?
    /// Drops cached window-size claims for windows no longer live (sizing GC).
    func retainWindowSizeClaims(for liveWindowIDs: Set<Int>)
    /// Drops the cached window-size claim for a single window (e.g. on its close).
    func removeWindowSizeClaim(windowId: Int)
    /// Creates a tmux window in-band and reports the new `@id` (or nil) back.
    @discardableResult func sendNewWindow(_ command: String, completion: @escaping (Int?) -> Void) -> Bool
    /// Creates a tmux pane in-band and reports the new `%id` (or nil) back.
    @discardableResult func sendNewPane(_ command: String, completion: @escaping (Int?) -> Void) -> Bool
    /// Sends a window-reorder command batch with optional verification callback.
    @discardableResult func sendWindowReorder(_ commands: [String], verification: ((Bool) -> Void)?) -> Bool
    /// Forwards typed input to a pane.
    @discardableResult func sendKeys(paneId: Int, data: Data) -> Bool
    /// Forwards a named key (Enter, Escape, an arrow…) to a pane.
    ///
    /// Separate from ``sendKeys(paneId:data:)`` because tmux names these rather than taking
    /// their bytes, so the caller passes a validated name and never a raw escape sequence.
    @discardableResult func sendKey(paneId: Int, key: RemoteTmuxKeyName) -> Bool
    /// Freezes the mirror and reconnects after an unusable control stream.
    ///
    /// Spelled without a default argument, unlike the concrete implementation: a protocol
    /// requirement cannot carry one, so callers that want the common case pass `false`
    /// explicitly. See the implementation for what `preservingBackoff` protects against.
    func beginReconnecting(preservingBackoff: Bool)
    /// Replays a pane's captured contents into a freshly-mounted surface, clearing
    /// that surface's scrollback first when the capture carries the pane's own
    /// history. Returns the id of the pane-seed transaction, or nil when no seed
    /// started; a caller that still owes the surface a seed (the deferred full
    /// reseed) retries on that nil rather than leaving the pane blank.
    /// `clearScrollback` has no default here because a protocol requirement can't
    /// carry one, so every call through the source names it.
    @discardableResult
    func seedPane(paneId: Int, clearScrollback: Bool) -> UUID?
    /// Reports a pane's terminal colors to the remote tmux (kept across reconnects).
    func setPaneColors(_ colors: RemoteTmuxPaneColors, paneId: Int)
    /// Forgets a pane's reported colors when its mirror goes away.
    func removePaneColors(paneId: Int)
    /// Ends per-pane cwd / reflow / header subscriptions when a pane's mirror goes away.
    func unsubscribePanePath(paneId: Int)
    func unsubscribePaneReflow(paneId: Int)
    func unsubscribePaneHeader(paneId: Int)
    func unsubscribePaneAgent(paneId: Int)
    /// Sizes one window's grid (per-window `refresh-client -C`, with fallback).
    func setWindowSize(windowId: Int, columns: Int, rows: Int)
    /// Updates the cached session name (after a confirmed rename).
    func setSessionName(_ name: String)
    /// Applies a reordered window list to the cached order.
    func applyWindowReorder(_ reordered: [Int])
    /// Queries the foreground state of a window's panes.
    func queryWindowActivity(windowId: Int, completion: @escaping ([Int: RemoteTmuxPaneForegroundState]?) -> Void)
    /// Queries the foreground state of a single pane.
    func queryPaneActivity(paneId: Int, completion: @escaping ([Int: RemoteTmuxPaneForegroundState]?) -> Void)
    /// Pastes text into a pane.
    @discardableResult func pastePane(paneId: Int, text: String) -> Bool

    /// Replaces the identity pairs published into this session's remote tmux
    /// environment (issue #833). The source publishes them when the stream is ready
    /// and again after every reconnect, so a shell inside the session can find its
    /// local mirror.
    func setMirrorEnvironment(_ pairs: [String: String])
}

/// GA: one control connection *is* one session, so the connection is its own source.
extension RemoteTmuxControlConnection: RemoteTmuxSessionSource {
    // All source members other than the lifecycle shims below are already stored
    // properties / methods on the GA connection, so conformance is free.
    func releaseMirror() {}

    func endSession(kill: Bool) {
        // GA teardown still uses the controller's existing detach/one-shot kill path;
        // this conformance keeps shared lifecycle call sites source-dispatched without
        // changing the dedicated transport's ordering guarantees.
    }

    func addObserver(_ observers: RemoteTmuxSessionObservers) -> UUID {
        addObserver(
            onPaneOutput: observers.onPaneOutput,
            onPaneSeed: observers.onPaneSeed,
            onPaneCwd: observers.onPaneCwd,
            onPaneReflow: observers.onPaneReflow,
            onPaneTitleChanged: observers.onPaneTitleChanged,
            onActivePaneChanged: observers.onActivePaneChanged,
            onSessionChanged: observers.onSessionChanged,
            onPaneAgent: observers.onPaneAgent,
            onTopologyChanged: observers.onTopologyChanged,
            onReconnectReady: observers.onReconnectReady,
            onExit: observers.onExit,
            onConnectionStateChanged: observers.onConnectionStateChanged,
            onAuthRequired: observers.onAuthRequired
        )
    }
}

extension RemoteTmuxSessionSource {
    func window(id: Int) -> RemoteTmuxWindow? { windowsByID[id] }
    func activePane(windowId: Int) -> Int? { activePaneByWindow[windowId] }
    func paneHeaderLabel(paneId: Int) -> String? { paneHeaderLabels[paneId] }
    func paneTitleMetadata(paneId: Int) -> RemoteTmuxPaneTitleMetadata? { paneTitleMetadataByPane[paneId] }
    func titleRowPlacement(windowId: Int) -> RemoteTmuxPaneTitleRowPlacement? {
        windowTitleRowPlacements[windowId]
    }

    /// `clearScrollback: true` is the default the concrete connection declares; a protocol cannot
    /// carry a default argument, so it lives here instead.
    @discardableResult
    func seedPane(paneId: Int) -> UUID? {
        seedPane(paneId: paneId, clearScrollback: true)
    }
}
