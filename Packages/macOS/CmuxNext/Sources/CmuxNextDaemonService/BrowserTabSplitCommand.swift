public import CmuxNextDaemon
public import CmuxNextLayout
import CmuxNextCompat
import CmuxNextWakeups

/// A browser tab opened straight into a new split of its pane (`frontend-browser-tab-split-v1`):
/// one `new-frontend-browser-tab {pane, split}`, one daemon commit and one `pane-added` delta. The
/// old way made the tab in the source pane and moved it to a new split once the store listed it
/// (`LinkOpener.move`): two daemon round trips before the split showed, and the opening played on
/// the source pane first (Leo 2026-11-03). The split shows in the caller's turn with a stand-in tab
/// (``ProvisionalTab/browser(_:)``) in its provisional pane, as a New Tab page's split does; the
/// daemon's pane replaces it by its client-minted id. Carried from austinywang's #23032.
public struct BrowserTabSplitCommand: Sendable {
    /// The pane the split is made from.
    public let pane: CmuxNextDaemon.PaneID
    /// The side of `pane` the new pane goes.
    public let direction: SplitDirection
    /// The address the tab opens (its stand-in shows it as its title).
    public let url: String
    /// Set for Insert New at a divider: the split wraps `around` and shows its sizing instead of the even one.
    public let insertion: DividerInsertion?
    /// The tab's engine tag (`cef`, `webkit`) when the app renders its stand-in's page in the click's turn (this
    /// Mac's daemon); nil: the stand-in has no page until the daemon's tab makes it.
    public let engine: String?
    /// Its browser profile id (with `engine`); nil is `default`.
    public let profile: String?
    /// Set: the tab is another computer's terminal `remote` (`new-remote-terminal-tab {pane, split}`,
    /// `remote-terminal-tab-split-v1`), not a page, and its stand-in shows `url` as its title.
    public private(set) var remote: RemoteTerminalRef?
    /// The new pane goes before `pane` (a left or up split, ``ConversationTabSplit/before``).
    public private(set) var before = false

    /// - Parameters:
    ///   - pane: the pane the split is made from.
    ///   - direction: the side of `pane` the new pane goes.
    ///   - url: the address the tab opens.
    ///   - engine: the stand-in's page engine (``engine``); nil for no page until the reply.
    ///   - profile: its browser profile id.
    public init(pane: CmuxNextDaemon.PaneID, direction: SplitDirection, url: String, insertion: DividerInsertion? = nil,
                engine: String? = nil, profile: String? = nil) {
        self.pane = pane
        self.direction = direction
        self.url = url
        self.insertion = insertion
        self.engine = engine
        self.profile = profile
    }

    /// A tab of another computer's terminal `ref` straight in a new split of `pane`, its stand-in titled `title`: the
    /// split shows in the caller's turn, before that computer has made the terminal (``isServed(remoteTerminalsBy:)``).
    /// `before`: the pane goes on the left or top of `pane` (Split Left, Split Up).
    public init(pane: CmuxNextDaemon.PaneID, direction: SplitDirection, remote ref: RemoteTerminalRef, title: String, before: Bool = false) {
        self.init(pane: pane, direction: direction, url: title)
        remote = ref
        self.before = before
    }

    /// Whether `daemon` makes a remote-terminal tab straight in a split, under the client's pane id.
    @MainActor public static func isServed(remoteTerminalsBy daemon: DaemonService) -> Bool {
        daemon.supports(DaemonCapability.remoteTerminalTabSplit.rawValue) && daemon.supports(DaemonCapability.splitClientKeys.rawValue)
    }

    /// Whether `daemon` opens a browser tab straight into a split; else the caller makes it in
    /// the source pane and moves it.
    @MainActor public static func isServed(by daemon: DaemonService) -> Bool {
        daemon.supports(DaemonCapability.frontendBrowserTabSplit.rawValue) && daemon.supports(DaemonCapability.splitClientKeys.rawValue)
    }

    /// Shows the split with the tab's stand-in now (the store's intent log), before any await, and the
    /// even sizing of `layout`'s chain around `shown` (the pane's layout id), as a terminal split does. The
    /// returned work sends `create` with the request's `split` and answers the daemon's surface, or
    /// nil when the person closed the new pane first (its tab closes when it arrives,
    /// CancelledCreation). A refusal takes the split and its sizing away again and rethrows.
    /// `minted` runs with the new pane's client-minted id (`pane_<32 hex>`, which the stand-in's pane and
    /// the daemon's pane both carry) before the stand-in is in the store, so before either has a page;
    /// `settled` runs with that id and the daemon's surface once a reply names it. Not on an error: a timeout or a
    /// lost connection can follow a commit whose reply is dropped, and its pane must still mount marked (review of #37733).
    /// `handOver` (a stand-in with a page, ``engine``) runs once with the stand-in's tab id and the daemon's surface
    /// once its tab is listed, or nil when the split was refused or closed first: the caller moves the stand-in's page
    /// to the daemon's tab (if no pane asked for it first) or releases it.
    /// `shownStandIn` runs once with the stand-in's surface as soon as the split shows (in the caller's turn), so the
    /// caller can focus the new pane then instead of a daemon round trip and a `pane-added` later: the focus (the panes'
    /// dimming, the omnibar) moving then kept the split changing for about 1 s after its page showed (Leo: "fix new-tab
    /// animation in split").
    @MainActor
    public func intendNow(on daemon: DaemonService, layout: LayoutModel?, shown: CmuxNextLayout.PaneID,
                          handOver: (@MainActor (_ standIn: String, _ surface: SurfaceID?) -> Void)? = nil,
                          minted: (@MainActor (_ paneID: String) -> Void)? = nil,
                          settled: (@MainActor (_ paneID: String, _ surface: SurfaceID?) -> Void)? = nil,
                          shownStandIn: (@MainActor (_ surface: SurfaceID) -> Void)? = nil)
        -> @MainActor (_ create: (ConversationTabSplit) async throws -> SurfaceID) async throws -> SurfaceID? {
        let atomicPolicy: SplitSizingPolicy? = insertion == nil && daemon.supports(DaemonCapability.splitSizingPolicy.rawValue)
            ? layout.map { $0.splitSizing == .even ? .even : .halve }
            : nil
        let changes = atomicPolicy != nil ? []
            : (insertion?.sizing ?? layout?.splitSizingChanges(splitting: shown, axis: direction == .right ? .horizontal : .vertical) ?? [])
        let sizing = changes.isEmpty ? nil : layout?.showSplitSizing(changes)
        let tab = ProvisionalTab(), handOver = engine == nil ? nil : handOver
        let provisional = ProvisionalPane(holding: remote.map { tab.remoteTerminal($0, title: url) } ?? tab.browser(url, engine: engine, profile: profile))
            .wrapping(insertion?.around)
            .sized(atomicPolicy)
            .placed(before: before)
        minted?(provisional.paneID)
        let transaction = ClientTransactionID.generate(), store = daemon.store
        store.intend(.splitPane(pane: pane, direction: direction, ratio: 0.5, provisional: provisional), transaction: transaction)
        shownStandIn?(tab.surface)
        let request = ConversationTabSplit(direction: direction, paneID: provisional.paneID,
                                           splitID: daemon.supports(DaemonCapability.splitClientSplitID.rawValue) ? provisional.splitID : nil,
                                           around: insertion?.around, sizing: atomicPolicy, before: before)
        return { create in
            let surface: SurfaceID
            do { surface = try await create(request) } catch {
                handOver?(tab.id, nil)
                store.rejectIntent(transaction)
                if let sizing { layout?.cancelSplitSizing(sizing) }
                throw error
            }
            settled?(request.paneID, surface)
            ProvisionalTab.created(transaction, surface: surface, in: store)
            // Every event the daemon sent before the reply: the split settles there.
            if let sequence = await daemon.connection?.eventSequence() {
                store.noteSettled(transaction, at: sequence)
            } else {
                store.noteSettledAtNextSnapshot(transaction)
            }
            if store.creations.wasCancelled(transaction) {
                if let sizing { layout?.cancelSplitSizing(sizing) }
                handOver?(tab.id, nil)
                return nil
            }
            // The reply can come before the pane's events: wait for the daemon's pane to arrive before
            // committing split sizing or handing over so handles never see a stale stand-in (`PaneNotReady`).
            // Also wake immediately on cancellation so a cancelled split never hangs 30 s.
            let listed = await Self.listed(surface, in: store, transaction: transaction)
            let made: SurfaceID? = listed && !store.creations.wasCancelled(transaction) ? surface : nil
            if let sizing { if made != nil { layout?.commitSplitSizing(sizing) } else { layout?.cancelSplitSizing(sizing) } }
            handOver?(tab.id, made)
            return made
        }
    }

    /// Whether `store` lists the daemon's tab `surface` (its pane arrived), heard as it appears and given
    /// up after 30 s (or immediately when `transaction` is cancelled), as LinkOpener's move waits for a made tab.
    @MainActor static func listed(_ surface: SurfaceID, in store: DaemonStore, transaction: ClientTransactionID? = nil) async -> Bool {
        if let transaction, store.creations.wasCancelled(transaction) { return false }
        if store.tab(surface: surface) != nil { return true }
        let wait = Task { @MainActor () -> Bool in
            for await state in ObservationStream({
                _ = store.tabListRevision
                if let transaction, store.creations.wasCancelled(transaction) { return Optional(false) }
                if store.tab(surface: surface) != nil { return Optional(true) }
                return nil
            }) {
                if let resolved = state { return resolved }
            }
            return false
        }
        let bound = DemandTimer(owner: "BrowserTabSplitCommand.listed")
        bound.schedule(after: .seconds(30)) { @MainActor in wait.cancel() }
        defer { bound.cancel() }
        return await wait.value
    }
}

/// A browser tab a caller opens straight in a new split (`PaneBrowserTabOpener.open`'s `split`).
public struct BrowserTabSplitRequest {
    /// The side of the pane the split goes.
    public let direction: SplitDirection
    /// Runs with the new tab's surface once the daemon made it, or nil when it was refused or the
    /// person closed the new pane first.
    public let finished: @MainActor (SurfaceID?) -> Void
    /// Set for Insert New at a divider (``BrowserTabSplitCommand/insertion``).
    public let insertion: DividerInsertion?
    /// An agent asked for it (the CLI, MCP or a script): its pages are marked agent-driven before
    /// they exist, so no saved password fills and the agent's URL rules hold from the first load.
    public let agentDriven: Bool
    /// The new tab shows in its split but takes no focus: the keyboard stays where it is (a terminal
    /// program's link opened in the background).
    public let keepsFocus: Bool

    /// - Parameters:
    ///   - direction: the side of the pane the split goes.
    ///   - insertion: Insert New at a divider's target, `around` and sizing; nil for a plain split.
    ///   - agentDriven: the CLI, MCP or a script asked for it (``agentDriven``).
    ///   - keepsFocus: the new tab takes no focus (``keepsFocus``); false by default, as a person's open takes it.
    ///   - finished: runs with the new surface, or nil, once the daemon answered.
    public init(direction: SplitDirection, insertion: DividerInsertion? = nil, agentDriven: Bool = false, keepsFocus: Bool = false,
                finished: @escaping @MainActor (SurfaceID?) -> Void) {
        self.direction = direction
        self.insertion = insertion
        self.agentDriven = agentDriven
        self.keepsFocus = keepsFocus
        self.finished = finished
    }
}
