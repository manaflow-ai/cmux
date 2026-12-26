#if os(iOS)
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation

/// Counts the changes of ``MacSession/servedLink`` for Observation, which `MacSession` itself is not
/// part of. A link kept across a long suspension is served again with nothing else changing.
@MainActor
@Observable
final class ServedLinkChanges {
    private(set) var count = 0
    func note() { count += 1 }
}

/// One Mac's link and everything served on it: its own `LinkController`
/// (dial, retry, TURN path, heartbeat, transport), its workspace list, its
/// acpmux chats, its Feed items and its terminal tabs. The coordinator keeps
/// one per Mac it links (`MacLinkPolicy`), so two Macs work at once
/// (PROTOCOL.md "One link per Mac"). Nothing here reaches another Mac's link.
@MainActor
final class MacSession {
    let macID: String
    var name: String
    let link: LinkController
    let workspaces: WorkspaceSync
    let acpmux = AcpmuxHub()
    /// Separate ACP clients: VM-local session ids never collide with this Mac's.
    var cloudChats: [String: CloudChatRelay] = [:]
    let feed: LiveFeed
    let terminalFeed: TerminalFeed
    /// The Mac app's own Feed requests (held PRs, sign-ins, consent cards).
    let needsYou: MacNeedsYouFeed
    /// Workspace and tab changes on this Mac.
    let creation: LiveWorkspaceCreationBackend

    /// The last tree this Mac sent. The chats its rows are bound to stay in the hub (MEM-CAP).
    var tree: DaemonTree? {
        didSet { if let tree { acpmux.pin(Self.boundChats(tree), for: .workspaceRows) } }
    }
    /// The acpmux sessions' open asks go to the workspace rows at the next display frame
    /// (`LiveCoordinator.wire`): one mapping per frame, not per watch event.
    var pendingSyncScheduled = false
    /// Runs the pending sync at the next display frame (tests run it by hand).
    var nextFrame: @MainActor (@escaping @MainActor () -> Void) -> Void = NextDisplayFrame.schedule
    /// Pending syncs run (tests: one a frame, however many watch events the frame brought).
    private(set) var pendingSyncs = 0
    /// The link to this Mac (identity: a newer link replaces it).
    var currentLink: (any MacLink)?
    /// `currentLink` once its `auth` channel opened (at once without pairing keys): what
    /// terminal tabs, files, uploads and browser tabs open their channels on, so none of
    /// them reaches the Mac ahead of `auth` (hostd refuses those `unpaired`).
    var servedLink: (any MacLink)? {
        didSet { served.note() }
    }
    /// Observed: ``servedLink`` was set. A wait on it (a background wake's) follows this.
    let served = ServedLinkChanges()
    /// The pairing run on a link: input-lane channels (another stream, which can
    /// overtake `auth`) wait for it (review m6), and Retry re-runs a refused one (M2).
    var pairingGate: (link: any MacLink, passed: Task<Bool, Never>)?
    var pairingState: LinkPairing.State = .idle
    /// The phone's own next pairing attempt after a refusal (``LinkPairing/retryDelay(after:attempt:)``),
    /// and how many ran since this Mac last paired.
    var pairingRetry: Task<Void, Never>?
    /// Reopens this Mac's agents channel after it failed or closed under a live link (I62).
    let agentsKeeper = AgentsChannelKeeper()
    var pairingRetries = 0
    /// Terminal tabs of this Mac handed out, reattached on every new link.
    var terminals: [WeakTerminal] = []
    /// Whether this Mac's terminal tabs say it is offline (termfix-r13 D4).
    var terminalsOffline = false
    /// When this link last stopped being connected (nil: connected or idle).
    var linkDownSince: ContinuousClock.Instant?
    var offlineTask: Task<Void, Never>?
    /// Why the chat (acpmux) channel failed on the current link, shown in the status line.
    var chatsError: String?
    var daemonError: String?
    /// Binds a list the Mac's host refused as unavailable (cmux on it stopped or restarting) again, with backoff and no
    /// last try, while its link stays this Mac's (`LiveCoordinator+WorkspacesRefusal.swift`).
    var workspacesRefusalRetry: (id: UUID, task: Task<Void, Never>)?
    /// The refusal's loop waited out a turn (the link down, the app in the background): its backoff starts over
    /// when the link is back or the app in front (`wakeWorkspacesRefusalRetry`).
    var workspacesRefusalRetryMissed = false
    /// `loadWorkspaces` runs under way (a bind, Retry, a rebind's try): a refusal retry waits for them to end.
    var workspacesLoadsInFlight = 0
    var workspacesTimeout: Task<Void, Never>?
    /// The workspaces bound again by themselves after their channel was lost on `link`, a link that
    /// stays up (bounded, `RetryBounds.workspacesRebindDelay`). One per session, and only for its
    /// own link: a bind that holds, a bind of the coordinator's own (a link served, Retry), a newer
    /// link (`linkChanged`, also a link that closed) or the Mac's removal ends it.
    struct WorkspacesRebind {
        let id: UUID
        let link: any MacLink
        let task: Task<Void, Never>
        /// The try under way: the list's deadline ends one that did not bring it in time.
        var attempt: Task<Void, Never>?
    }
    var workspacesRebind: WorkspacesRebind?
    /// The list's channel was lost on the served link and nothing has bound it since. Set by the loss;
    /// cleared by a bind (a try's, Retry's, a new link's) and by the rebind's last try saying so.
    /// While it is set and no rebind runs (the link went down under the rebind), the link coming back
    /// connected binds the list again (`workspacesLinkBack`).
    var workspacesLost = false
    /// The rebind's tries ran out on a link that stayed up (`rebindWorkspaces`): the list is still
    /// lost, and binds again once that link drops and connects again (`workspacesLinkBack`), not on
    /// every phase change of a link that stayed up. Before, running out cleared `workspacesLost`, so
    /// nothing but Retry or a new link bound the list again, and its rows stayed dimmed for good
    /// while the Mac showed online.
    var workspacesAwaitLinkDrop = false
    /// When the link, connected, lost its route while `workspacesAwaitLinkDrop` was set: a route
    /// back after ``LiveCoordinator/noPathDrop`` counts as the link's return.
    var workspacesNoPathSince: ContinuousClock.Instant?
    /// The rebind's tries made while the link said no route and the Mac did not answer: their own
    /// backoff (`LiveCoordinator.uncountedRebindDelay`), apart from the six counted tries.
    var workspacesUncountedTries = 0
    /// The Mac answered the rebind's try under way: an open it refused, or reply bytes on its line.
    var workspacesTryHeard = false
    /// The rebind tries this link used (`RetryBounds.workspacesRebindDelay`), and when the list last
    /// came back from one (stamped in the step that marks it live, `onTree`): a loss within
    /// `RetryBounds.workspacesRebindHeld` of that keeps counting.
    /// A new link and a bind of the coordinator's own (a link served, Retry) start them over.
    var workspacesRebindTries = 0
    var workspacesRebindHeldSince: ContinuousClock.Instant?
    /// The link fed this Mac's data and connection state (cleared when it closes).
    var fedData = false
    /// The Mac's first list is being drawn page by page (`WorkspaceSync.onFirstRows`): set when its
    /// first rows went into a store that held none of this Mac, cleared by the whole tree.
    var showsFirstRows = false
    /// The Mac's host predates the `version` service (link protocol 1).
    var outdated = false

    struct WeakTerminal {
        weak var session: DaemonTerminalSession?
        /// The tab the session was made for (what the list is asked about, `terminalsListed`).
        var tabID: String?
    }

    init(macID: String, name: String, link: LinkController, deviceID: String, deviceName: String, feedStore: FeedStore,
         feedOverride: Bool? = nil) {
        self.macID = macID
        self.name = name
        self.link = link
        workspaces = WorkspaceSync(deviceID: deviceID, deviceName: deviceName)
        feed = LiveFeed(store: feedStore, hub: nil, place: { _ in nil })
        feed.macID = macID.isEmpty ? nil : macID
        feed.macName = name
        feed.cardsOverride = feedOverride
        terminalFeed = TerminalFeed(store: feedStore)
        needsYou = MacNeedsYouFeed(store: feedStore)
        creation = LiveWorkspaceCreationBackend(sync: workspaces, link: link, acpmux: nil)
        feed.hub = acpmux
        feed.terminal = terminalFeed
        creation.attach(acpmux: acpmux)
        workspaces.onLineGoing = { [weak self] in self?.runPendingSync() }
        // The open chat's older pages are read ahead only when nothing else wants this Mac's link:
        // never during the Workspaces list's full read, nor on a slow round trip.
        acpmux.prefetchSignals = { [weak self] in
            var now = ChatPrefetchConditions()
            guard let self else { return now }
            now.workspacesListRead = self.workspaces.readsWholeList
            let reading = self.currentLink?.linkReading
            now.rttMillis = reading?.rttMillis
            now.rttP50Millis = reading?.rttP50Millis
            return now
        }
    }

    /// Maps the sessions' asks and titles into the workspace rows at the next display frame,
    /// once however many watch events the frame brought (each one mapped them, on the main
    /// thread, while a busy Mac's agents streamed).
    func schedulePendingSync() {
        guard !pendingSyncScheduled else { return }
        pendingSyncScheduled = true
        nextFrame { [weak self] in self?.runPendingSync() }
    }

    /// The pending sync now: at its frame, or as the daemon line goes (`WorkspaceSync.onLineGoing`),
    /// so the asks a watch event brought in the last frame reach the rows on that line.
    func runPendingSync() {
        guard pendingSyncScheduled else { return }
        pendingSyncScheduled = false
        pendingSyncs += 1
        workspaces.setPending(acpmux.sessions.mapValues { $0.pendingPermissions > 0 },
                              waitingFor: feed.waitingFor,
                              chatTitles: acpmux.sessions.compactMapValues(\.title))
    }

    /// The chats the workspace rows the phone holds are bound to (their agent tabs'
    /// `agent_session`), in the rows' order: an unnamed chat tab and its row read as the chat's
    /// title (`chatTitles`), which the hub's row of it carries, so the hub keeps them however many
    /// chats the Mac has (``AcpmuxHub/pin(_:for:)``; past its 256, the first rows').
    static func boundChats(_ tree: DaemonTree) -> [String] {
        (tree.workspaces + tree.homeWorkspaces).flatMap { workspace in
            workspace.tabStubs.compactMap { tree.agentTabs[$0.id]?.session }
        }
    }

    /// Where an acpmux session of this Mac lives (workspace and tab).
    func place(sessionID: String) -> LiveFeed.Place? {
        guard let tree else { return nil }
        for workspace in tree.workspaces + tree.homeWorkspaces {
            for stub in workspace.tabStubs where tree.agentTabs[stub.id]?.session == sessionID {
                let title = workspace.tabs.first { $0.id == stub.id }?.title ?? ""
                return LiveFeed.Place(workspaceID: workspace.id, tabID: stub.id, workspaceTitle: workspace.title, tabTitle: title)
            }
        }
        return nil
    }
}
#endif
