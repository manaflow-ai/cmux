public import CmuxNextDaemon
import CmuxNextCompat
import os

/// The launch snapshot's standing once the live tree applied (cmux-window-rules `launch`, cmuxterm-hq#12660).
///
/// The launch window is drawn from the snapshot file the defaults name (`cmuxNext.launchSnapshotPath.<session>`)
/// before the daemon answers. That file can belong to another session: a daemon state reset that kept the default, a
/// backup that restored only one of the two, two copies of a build with one bundle id. The window then showed
/// workspaces the daemon does not have, and the launch made a New Tab workspace to stand in for them instead of
/// showing Home. `WindowManager.restore` asks here once the live tree applied: a stale snapshot is dropped from the
/// launch window, so the restore goes on as a launch with nothing to restore, which lands on Home. A current one
/// changes nothing.
///
/// The launch ops' plain methods and types are generated from cmux-tui/spec/window-rules-ops.json (WindowRulesFrontPlugin).
extension WindowRules {
    /// Whether the snapshot is stale: written by another session, or showing workspaces the daemon lacks.
    /// False when the FFI does not answer (one pinned before `window_launch_snapshot_verdict`): the launch
    /// keeps what it drew, as before.
    public func launchSnapshotIsStale(_ facts: LaunchSnapshotFacts) -> Bool {
        guard let verdict = launchSnapshotVerdict(facts), verdict != "current" else { return false }
        Self.launchLog.notice("launch snapshot stale (\(verdict, privacy: .public)): launching as with nothing to restore")
        return true
    }

    /// ``launchSnapshotIsStale(_:)`` for the launch window: `listed` its snapshot workspaces (nil: it drew none, so
    /// nothing is stale), `shown` its shown one, `isLive` whether the live tree has a workspace.
    public func launchSnapshotIsStale(snapshot: String?, live: String?, shown: String?, listed: [String]?,
                                      isLive: (String) -> Bool) -> Bool {
        guard let listed else { return false }
        let named = Set(listed + (shown.map { [$0] } ?? []))
        return launchSnapshotIsStale(LaunchSnapshotFacts(snapshotSession: snapshot, liveSession: live, shown: shown, listed: listed,
                                                         live: named.filter(isLive).sorted()))
    }

    /// Where the person last was, from the daemon's saved front window: Home is said, never read off a missing tab.
    public nonisolated enum LastFront: Equatable, Sendable {
        /// No saved window: a true first launch.
        case nothing
        /// The home workspace, or classic Home's top page.
        case home
        case workspace(String, pane: String?, tab: String?)
    }

    /// Where the launch's front window lands (cmux-window-rules `launch::landing`).
    public nonisolated enum LaunchLanding: Equatable, Sendable {
        /// `why`: `firstLaunch`, `lastWasHome` or `unknownWorkspace`.
        case home(why: String)
        case workspace(String, pane: String?, tab: String?)

        init?(_ answer: LaunchAnswer) {
            if answer.kind == "workspace", let workspace = answer.workspace {
                self = .workspace(workspace, pane: answer.pane, tab: answer.tab)
            } else if answer.kind == "home" {
                self = .home(why: answer.why ?? "")
            } else {
                return nil
            }
        }
    }

    /// Where a launch lands (Leo 2026-11-18: "if it's not first time and the user was on a workspace and a tab, obv
    /// just take them there"; "ofc reopening home if they were prev on home is fine"). Nil when the FFI does not
    /// answer (one pinned before `window_launch_landing`): the restore keeps what it showed, as before.
    public func launchLanding(last: LastFront, workspaceLive: Bool, tab: TabStanding) -> LaunchLanding? {
        let encoded: LaunchLast = switch last {
        case .nothing: LaunchLast(kind: "nothing")
        case .home: LaunchLast(kind: "home")
        case let .workspace(id, pane, tab): LaunchLast(kind: "workspace", workspace: id, pane: pane, tab: tab)
        }
        return launchLandingAnswer(last: encoded, workspaceLive: workspaceLive, tab: tab).flatMap(LaunchLanding.init)
    }

    /// ``launchLanding(last:workspaceLive:tab:)`` for the relaunch's front saved window `record`, `workspace` the live
    /// tree's lookup. Its top page Home, or the home workspace, is Home; else its workspace and the tab its focused pane
    /// showed (a tab whose process ended after a reboot is `ended`: the daemon relaunches it). Nil for a window on
    /// another top page (Settings, History), which reopens on that page as saved, and when the FFI does not answer.
    @MainActor
    public func launchLanding(front record: WindowRecord, workspace: (String) -> WorkspaceModel?) -> LaunchLanding? {
        let id = record.workspaceKey?.rawValue, pane = id.flatMap { record.focusedPanes[$0] } ?? record.focusedPane
        let tab = pane.flatMap { record.selectedTabs[$0] }
        let live = id.flatMap(workspace).map { live in
            let saved = live.screens.lazy.flatMap(\.panes).first { $0.id == pane }?.tabs.first { $0.id == tab }
            return FrontLive(home: live.isAnyHome, tab: saved.map { FrontSaved(dead: $0.dead, relaunch: $0.relaunch != nil) })
        }
        return frontLandingAnswer(page: record.page, workspace: id, pane: pane, tab: tab, live: live).flatMap(LaunchLanding.init)
    }

    /// Lands Home for a relaunch whose saved workspace the daemon lacks, once Home's workspace is listed: no timer,
    /// each change of what `facts` reads asks the rule again. `land` gets the saved front window (never the active
    /// one). Ends when it landed, or when the window closed or the person moved on (the rule's `stop`), or at once
    /// when the FFI does not answer (one pinned before `window_launch_pending_home`).
    @MainActor
    public func landHomeWhenReady(_ facts: @escaping @MainActor @Sendable () -> PendingHome, land: @escaping @MainActor (String) -> Void) {
        Task { @MainActor in
            for await read in ObservationStream(facts) {
                guard let reply = pendingHomeStep(read), reply.step != "stop" else { return }
                if reply.step == "land", let window = reply.window { return land(window) }
            }
        }
    }

    /// What a launch opens fresh (Leo 2026-11-18: "fresh startup opening home is obv fine but if it's not first time
    /// and the user was on a workspace and a tab, obv just take them there"): Home or a New Tab workspace for an empty
    /// tree, a New Tab workspace when no saved window is open, and nothing while Home is not ensured yet. When the FFI
    /// does not answer (one pinned before `window_launch_fresh_landing`), the launch's path before the rule: it waited
    /// only for an `ensure_home` in flight (`ensureInFlight`), not for one this launch had not asked yet.
    public func freshLanding(_ facts: FreshFacts, ensureInFlight: Bool) -> FreshLanding {
        if let kind = freshLandingAnswer(facts) { return kind }
        if ensureInFlight { return .waitForHome }
        if !facts.emptyTree { return facts.noSavedWindowOpen ? .newTab : .saved }
        return facts.classicHome || !facts.homeEnsured ? .newTab : .home
    }

    private static let launchLog = Logger(subsystem: "com.cmuxterm.app.next", category: "window-rules")
}
