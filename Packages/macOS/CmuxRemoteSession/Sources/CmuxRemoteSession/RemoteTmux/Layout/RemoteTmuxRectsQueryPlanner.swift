/// Decides when and how a remote-tmux connection fetches pane rects for the window
/// layouts tmux announces.
///
/// A connection quarantines every announced layout until a `list-panes` reply supplies
/// its pane rects. A client resize makes tmux re-lay out every window of the session
/// and announce each one, often in many reads of the stream. This planner keeps the
/// connection from paying one query and one mirror rebuild per window:
///
/// - An announcement that repeats the layout a window's tree already came from needs
///   no fetch (``isRepeat(_:windowId:hasTree:)``).
/// - A layout staged while a rects reply is on its way is covered by that reply,
///   because tmux writes a command's reply after every notification it emitted before
///   running the command (``stage(windowId:layout:windowQueryInFlight:)``).
/// - Windows staged during one read of the stream are owed together, and go out when
///   the read ends as one `list-panes -s` when there are at least
///   ``sessionQueryMinimumWindows`` of them, or one `list-panes -t` each otherwise
///   (``planOwedQueries(afterStreamRead:awaitingQuery:)``).
///
/// The planner does no I/O. The connection reports what it sent and what resolved
/// through the `record…` methods and sends whatever the planner asks for.
///
/// ```swift
/// var planner = RemoteTmuxRectsQueryPlanner()
/// for id in 1...10 { _ = planner.stage(windowId: id, layout: nil, windowQueryInFlight: false) }
/// let request = planner.planOwedQueries(afterStreamRead: true) { _ in true }  // .session([1, 2, …, 10])
/// ```
public struct RemoteTmuxRectsQueryPlanner: Sendable {
    /// The window count from which owed windows share one `list-panes -s`.
    ///
    /// Below it, one `list-panes -t` per window is cheaper than listing every pane of a
    /// session that may hold hundreds of windows.
    public static let defaultSessionQueryMinimumWindows = 8

    /// Owed windows at or above this count go out as one session query.
    public let sessionQueryMinimumWindows: Int
    /// Whether a `list-panes -s` is on its way. Its reply covers every layout staged
    /// before it arrives, so nothing staged meanwhile needs a query of its own.
    public private(set) var isSessionQueryInFlight = false
    /// `list-panes -t` rects queries sent and not yet answered. Windows staged during a
    /// read of the stream while any are out wait for those replies and go out together.
    public private(set) var windowQueriesInFlight = 0
    /// Windows staged since the last plan whose rects have not been asked for yet.
    public private(set) var owedWindows: Set<Int> = []
    /// Whether this stream asks window by window however many windows are owed, because the
    /// stream before it ended with a session query unanswered (see ``reset()``).
    private var asksWindowByWindow = false
    /// The layout tmux last announced for each window whose tree is published or pending.
    private var stagedLayouts: [Int: RemoteTmuxRawLayoutKey] = [:]

    /// Creates a planner with nothing staged or in flight.
    ///
    /// - Parameter sessionQueryMinimumWindows: The owed-window count from which one
    ///   session query replaces per-window queries. Defaults to
    ///   ``defaultSessionQueryMinimumWindows``.
    public init(sessionQueryMinimumWindows: Int = Self.defaultSessionQueryMinimumWindows) {
        self.sessionQueryMinimumWindows = sessionQueryMinimumWindows
    }

    /// The layout key last staged for a window, if its tree still came from one.
    ///
    /// - Parameter windowId: The tmux window id.
    /// - Returns: The key, or `nil` when nothing was staged or the layout was forgotten.
    public func stagedLayout(windowId: Int) -> RemoteTmuxRawLayoutKey? {
        stagedLayouts[windowId]
    }

    /// Whether an announced layout repeats the one the window's tree came from.
    ///
    /// - Parameter key: The announced layout.
    /// - Parameter windowId: The tmux window id.
    /// - Parameter hasTree: Whether the window has a published, pending or initially
    ///   staged tree. Without one there is nothing the repeat could stand for.
    /// - Returns: `true` when the announcement needs no rects fetch.
    public func isRepeat(_ key: RemoteTmuxRawLayoutKey, windowId: Int, hasTree: Bool) -> Bool {
        hasTree && stagedLayouts[windowId] == key
    }

    /// Records a newly staged layout and decides whether the window owes a rects query.
    ///
    /// - Parameter windowId: The tmux window id.
    /// - Parameter layout: The announced layout, or `nil` when the caller has no raw
    ///   strings for it (the next announcement is then never a repeat).
    /// - Parameter windowQueryInFlight: Whether the window's own `list-panes -t` is on
    ///   its way.
    /// - Returns: `true` when the window now owes a query, `false` when a reply already
    ///   on its way covers this layout.
    public mutating func stage(
        windowId: Int, layout: RemoteTmuxRawLayoutKey?, windowQueryInFlight: Bool
    ) -> Bool {
        stagedLayouts[windowId] = layout
        if windowQueryInFlight || isSessionQueryInFlight { return false }
        owedWindows.insert(windowId)
        return true
    }

    /// Turns the owed windows into the queries to send now, and clears them.
    ///
    /// At the end of a read of the stream (`afterStreamRead`), owed windows wait while
    /// any per-window query is out, so a resize that changes a few windows per read
    /// asks for them together once those replies land. Outside a read there is no read
    /// end to wait for, so they go out now. Nothing goes out while a session query is
    /// on its way; its reply covers them.
    ///
    /// - Parameter afterStreamRead: Whether a read of the stream just ended.
    /// - Parameter awaitingQuery: Whether an owed window still has a pending layout
    ///   with no query of its own on the way. Windows that fail it are dropped.
    /// - Returns: The queries to send, or `nil` when nothing should go out yet.
    public mutating func planOwedQueries(
        afterStreamRead: Bool, awaitingQuery: (Int) -> Bool
    ) -> RemoteTmuxRectsQueryRequest? {
        guard !owedWindows.isEmpty, !isSessionQueryInFlight,
              !afterStreamRead || windowQueriesInFlight == 0
        else { return nil }
        let windows = owedWindows.filter(awaitingQuery).sorted()
        owedWindows.removeAll()
        guard !windows.isEmpty else { return nil }
        if windows.count >= sessionQueryMinimumWindows, !asksWindowByWindow { return .session(windows) }
        return .windows(windows)
    }

    /// Decides what happens to one pending window when a session query ends.
    ///
    /// A failed session query treats every pending window as missing from its reply.
    ///
    /// - Parameter windowId: The pending window.
    /// - Parameter inReply: Whether the session reply carried the window's panes.
    /// - Parameter windowQueryInFlight: Whether the window's own `list-panes -t` is on
    ///   its way.
    /// - Returns: The step to take. ``RemoteTmuxSessionRectsReplyStep/askAlone`` also
    ///   removes the window from ``owedWindows``.
    public mutating func sessionReplyStep(
        windowId: Int, inReply: Bool, windowQueryInFlight: Bool
    ) -> RemoteTmuxSessionRectsReplyStep {
        if inReply { return .publish }
        if windowQueryInFlight { return .wait }
        owedWindows.remove(windowId)
        return .askAlone
    }

    /// Records whether a session query was sent.
    ///
    /// - Parameter sent: Whether the command reached the writer.
    public mutating func recordSessionQuerySent(_ sent: Bool) {
        isSessionQueryInFlight = sent
    }

    /// Records that the session query's reply or failure arrived.
    public mutating func recordSessionQueryResolved() {
        isSessionQueryInFlight = false
    }

    /// Records that a `list-panes -t` rects query was sent.
    public mutating func recordWindowQuerySent() {
        windowQueriesInFlight += 1
    }

    /// Records that a `list-panes -t` rects query's reply or failure arrived.
    public mutating func recordWindowQueryResolved() {
        windowQueriesInFlight = max(0, windowQueriesInFlight - 1)
    }

    /// Forgets the layout a window's tree came from, after its pending layout was
    /// dropped without publishing. The next announcement of it is then not a repeat.
    ///
    /// - Parameter windowId: The tmux window id.
    public mutating func forgetLayout(windowId: Int) {
        stagedLayouts[windowId] = nil
    }

    /// Forgets everything about a window that closed.
    ///
    /// - Parameter windowId: The tmux window id.
    public mutating func forgetWindow(_ windowId: Int) {
        stagedLayouts[windowId] = nil
        owedWindows.remove(windowId)
    }

    /// Forgets every window not in a complete window list.
    ///
    /// - Parameter liveWindows: The ids tmux still reports.
    public mutating func retainWindows(_ liveWindows: Set<Int>) {
        stagedLayouts = stagedLayouts.filter { liveWindows.contains($0.key) }
        owedWindows.formIntersection(liveWindows)
    }

    /// Returns to the empty state for a new control-mode client.
    ///
    /// If the last stream ended with a session query unanswered, the new one asks window by
    /// window. A session reply can hold thousands of panes, and one larger than the parser's
    /// command-block limit ends the stream, so asking for it again would end every stream after it.
    public mutating func reset() {
        let sessionQueryWasLost = isSessionQueryInFlight
        self = Self(sessionQueryMinimumWindows: sessionQueryMinimumWindows)
        asksWindowByWindow = sessionQueryWasLost
    }
}
