import CmuxNextCompat

/// The store's keyed row changes (``WorkspaceRowChanges``): each write of a fact a sidebar row shows names the
/// session it wrote, after comparing, so only the workspaces with a tab of that chat map again. No caller says so:
/// a record's row facts report their own change (``Session``), and a record made or dropped reports from the one
/// place that keeps the records (``keep(_:key:remote:)``).
extension AgentTurnStateStore {
    #if DEBUG
    /// A store whose row changes nobody hears (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// A fact of `session` that a row shows changed (its state, detail, identity, last message or a title), or its
    /// record was made or dropped. `session` is the acpmux session id the records are keyed by, which is a chat
    /// tab's `agentSession.session` (`DaemonStore.tabs(agentSession:)`'s key), for this Mac's, a mirrored acpmux's
    /// and another machine's chats alike. Inside one write of the store (a push, a page of the watch) each session
    /// is named once, when the write ends.
    func rowChanged(_ session: String) {
        if rowWrites > 0 { rowsDirty.insert(session) } else { rows.changed(session: session) }
    }

    /// Ends a write that began with `rowWrites += 1`: the outermost one names every session it changed, in one report.
    func endRowWrite() {
        rowWrites -= 1
        guard rowWrites == 0, !rowsDirty.isEmpty else { return }
        var changed: Set<String> = []
        swap(&changed, &rowsDirty)
        rows.batch { for session in changed { rows.changed(session: session) } }
    }

    /// This Mac's host or the mirrored hosts changed: whether a chat tab reads its facts here turns on its tab's
    /// host, and the store knows sessions, not which host's tab shows one. So every row with a chat may change:
    /// every row is named. Written once at launch, and when a mirrored acpmux's watch is made.
    func hostsChanged() {
        rows.changedAll("AgentTurnStateStore.hosts")
    }
}
