#if os(iOS)
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxMobileTerminal
import CmuxMobileTransport
import CmuxMobileWorkspaces
import CmuxTabsKit
import SwiftUI
import UIKit
import Observation
import OSLog
import os

private let warmLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal")

/// Plugs CmuxMobileTerminal into the workspace tabs in its embedded chrome: TabsKit
/// owns the status bar area and the toolbar, the terminal's actions go into
/// the page menu, and the grid card is a snapshot of the page (no second live
/// surface). One host (model + controller) per tab. The `warmLimit` most
/// recently shown tabs keep their surface and attached session, so switching
/// between them needs no reattach and no new surface; an older one is cooled
/// (session detached, surface released) and keeps its last frame, which its
/// page shows at once, dimmed, while it reattaches.
@MainActor
final class GhosttyTerminalTabContent: TerminalTabContent {
    /// Live Ghostty surfaces (and Mac attaches) kept across tab switches.
    static let warmLimit = 4
    private var hosts: [String: TerminalTabHost] = [:]
    private var warm = TerminalWarmSet<String>(limit: GhosttyTerminalTabContent.warmLimit)
    /// Cooled tabs' pages as last seen, only while they are not on disk (no `frameStore`): a
    /// cooled tab's frame otherwise waits in its JPEG, read back when its next host is built
    /// (as a cold launch does), not as a full-size image in memory for as long as the tab is
    /// open. A memory warning lets these go.
    private var lastFrames: [TerminalFrameKey: UIImage] = [:]
    /// The frame identity captured when each live host was built. This keeps
    /// a frame tied to the account that owned it even if auth changes later.
    private var hostFrameKeys: [String: TerminalFrameKey] = [:]
    private var frameLifecycle = TerminalFrameLifecycle()
    /// Cooled tabs' places in their scrollback (a reader away from the
    /// prompt), handed to the tab's next host so its replay puts the reader
    /// back (Leo, 2026-11-14). A tab that followed the prompt has none.
    private var scrollPlaces: [String: TerminalScrollPlace] = [:]
    /// Tabs whose host runs on a live session (the rest show the connecting
    /// placeholder, or the mock in DEBUG mock mode).
    private var liveTabs: Set<String> = []
    private var workspaceOwner: [String: String] = [:]
    /// Each host's Mac. Tab ids (`s<surface>`) repeat across Macs: a tab of
    /// another Mac with the same id gets its own host, never this one.
    private var hostMacs: [String: String] = [:]
    /// Per tab: "Reattaching…" in the title pill after a slow reattach (P5),
    /// fed from the host model's `connectionState` while the tab has a host.
    private var indicators: [String: ReattachIndicator<ContinuousClock>] = [:]
    /// Per tab: its host's model once built, for the workspace's top toast (``pageNotice(for:)``).
    /// Made on first read and kept, so a toast that read it before the host existed is told.
    private var noticeModels: [String: TerminalNoticeModel] = [:]
    /// What each tab's page and card show; a placeholder host is swapped for
    /// the live one in place, so a page already on screen attaches (R1-0).
    private var slots: [String: TerminalTabSlot] = [:]
    /// Tabs on a placeholder session and where they live, offered their live
    /// session on every live-data change (`liveDataChanged`).
    private var upgrade = TerminalTabUpgrade()
    private var placeholderTabs: [String: (tab: WorkspaceTab, workspace: Workspace)] = [:]
    /// Last frames kept across launches.
    var frameStore: TerminalFrameStore? = .standard
    /// Each tab's composer draft, kept across rebuilds and launches (nil: not kept).
    var drafts: ComposerDraftStore? = .shared
    /// The signed-in account that owns the linked Macs. Unscoped frames are
    /// never loaded or saved when auth has not resolved to a stable ID.
    var accountUserIDProvider: (@MainActor () -> String?)?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var obscuredObservers: [NSObjectProtocol] = []
    /// The app is in the foreground: only then does a shown terminal size
    /// its Mac terminal (PROTOCOL.md, "Terminal size claims").
    private var appActive = UIApplication.shared.applicationState != .background
    /// The app resigned active in the foreground (the app switcher, Control
    /// Center, Notification Center, a system alert, Face ID) and did not
    /// become active again. Only the notifications set it, so a page built
    /// during launch (inactive for a moment) claims as before.
    private var resignedActive = false
    /// A sheet or alert of the shell is over every page (Share, a team's
    /// invite or appearance, a machine invite); set by the shell.
    var shellCovered = false {
        didSet { if shellCovered != oldValue { updateObscured() } }
    }
    /// The person is not looking at the app's terminals: the system's UI, the
    /// app lock or a shell sheet is over the app (`TerminalModel.setAppObscured`).
    private var appObscured: Bool { resignedActive || shellCovered || NotificationRouter.shared.appLocked }
    /// Back from the background since the last resign: a tapped notification's
    /// route may be about to move the phone off the page it left on.
    private var returnedFromBackground = false
    /// Bumped by every resign and activation: a stale route settle stops.
    private var routeSettle = 0

    init() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // The background (or the lock screen) releases every
                // terminal's size at once. A short background task keeps the
                // app running for the releases to reach the Mac (bounded:
                // the Mac's size lease covers a release that never lands)
                // and while the frames for the next cold launch are saved.
                let release = SizeReleaseBackgroundTask()
                release.begin()
                self?.setAppActive(false)
                self?.saveFrames()
                release.endAfter(.seconds(2))
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setAppActive(true) }
        }
        // The app switcher, Control Center, Notification Center, a system alert or Face ID over
        // the app (it stays in the foreground) releases after the leave's delay, like a sheet; the
        // app lock covers it until unlocked. Becoming active (and unlocked) claims again.
        let center = NotificationCenter.default
        obscuredObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setResignedActive(true) }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            },
            center.addObserver(forName: NotificationRouter.appLockChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateObscured() }
            },
        ]
        // A cooled tab's frame in memory is only a still for its next page: it can go. So can
        // every attach started ahead of a page, and none starts for a while.
        MemoryPressure.shared.register(self) { [weak self] in
            self?.lastFrames = [:]
            self?.ahead.relieve()
        }
    }

    // MARK: Attach ahead

    /// A tab of a Mac: tab ids repeat across Macs.
    struct AheadKey: Hashable, Sendable {
        let macID: String
        let tabID: String
    }

    /// Attaches started on touch-down, before the page exists (`attachAhead(for:in:)`):
    /// app-wide at most 3, each let go after 20 s untaken, none while memory is short or
    /// for a minute after a memory warning. Not in the warm set: a page that adopts one
    /// counts it there from then on.
    let ahead = TerminalAttachAhead<AheadKey>(memoryLow: { GhosttyTerminalTabContent.memoryIsShort() })

    /// Under 200 MB left before the system's limit for this app. Zero means the system does
    /// not say (the simulator, macOS): not short.
    nonisolated static func memoryIsShort() -> Bool {
        let available = os_proc_available_memory()
        return available > 0 && available < 200 * 1024 * 1024
    }

    func attachAhead(for tab: WorkspaceTab, in workspace: Workspace) {
        guard tab.kind == .terminal, !tab.hasEndedShell, !tab.isProvisional, let sessionProvider else { return }
        // A live host already shows it (a warm tab): nothing to start.
        if hosts[tab.id] != nil, liveTabs.contains(tab.id), hostMacs[tab.id] == workspace.macID { return }
        ahead.warm(AheadKey(macID: workspace.macID, tabID: tab.id)) { sessionProvider(tab, workspace.macID) }
    }

    func letGoAttachAhead() {
        ahead.letGo { _ in true }
    }

    /// Internal for tests: the resign-active and become-active observers call it.
    func setResignedActive(_ resigned: Bool) {
        routeSettle &+= 1
        resignedActive = resigned
        updateObscured()
    }

    /// Active again. Back from the background, a tapped notification's route lands on the main
    /// actor around now and moves the phone to another page: the page it left on claims nothing
    /// until no route waits and the turn that opens it has run, or it would resize the Mac's pane
    /// and give it back a second later (two resizes for nothing). Bounded: 1.5 s at most.
    func becameActive() {
        guard returnedFromBackground else { return setResignedActive(false) }
        returnedFromBackground = false
        routeSettle &+= 1
        let generation = routeSettle
        settleRoute(generation, turns: 2)
        // An intentional, bounded cap on a route that waits for its Mac (not a synchronization wait).
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.routeSettle == generation, self.resignedActive else { return }
            self.setResignedActive(false)
        }
    }

    private func settleRoute(_ generation: Int, turns: Int) {
        guard routeSettle == generation, resignedActive else { return }
        if NotificationRouter.shared.pending != nil {
            // The shell opens it on its change (ShellView); claim after the turn that does.
            withObservationTracking { _ = NotificationRouter.shared.pending } onChange: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.settleRoute(generation, turns: 1) } }
            }
            return
        }
        guard turns > 0 else { return setResignedActive(false) }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.settleRoute(generation, turns: turns - 1) }
        }
    }

    private func updateObscured() {
        let obscured = appObscured
        for host in hosts.values { host.model.setAppObscured(obscured) }
    }

    /// Internal for tests: the background and foreground observers call it.
    func setAppActive(_ active: Bool) {
        if active, !appActive { returnedFromBackground = true }
        appActive = active
        previewSweeper.wake()
        // In the background no page opens: attaches started ahead go now, not after their grace.
        if !active { ahead.reset() }
        for host in hosts.values { host.model.setAppActive(active) }
    }

    private func frameKey(surfaceID: String, macID: String?) -> TerminalFrameKey? {
        guard let accountID = accountUserIDProvider?(), !accountID.isEmpty,
              let macID, !macID.isEmpty else { return nil }
        return TerminalFrameKey(accountID: accountID, macID: macID, surfaceID: surfaceID)
    }

    private func frameKey(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalFrameKey? {
        frameKey(surfaceID: tab.id, macID: workspace.macID)
    }

    /// How a page of `macID` is drawn now (`TerminalFrameStamp`): saved with each frame, and a
    /// kept frame is loaded only when it was drawn the same way.
    func frameStamp(macID: String?) -> TerminalFrameStamp {
        // The ground too: without a theme of the Mac's, the phone's default colours (which
        // follow Match Mac theme) draw the page.
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        TerminalModel.pageBackground(macID: macID).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let ground = "ground = \(Int((red * 255).rounded())),\(Int((green * 255).rounded())),\(Int((blue * 255).rounded()))"
        return TerminalFrameStamp(fontSize: CmuxMobilePreferences.terminalFontSize(),
                                  themeLines: (CmuxMobileTerminalThemes.shared.theme(for: macID)?.lines ?? []) + [ground])
    }

    /// Going to the background: each live page's frame goes to disk, so a
    /// later cold launch restoring the tab shows it at once. Captured here,
    /// encoded off the main thread (`writeFrame`); a JPEG of a phone page
    /// takes tens of milliseconds, well inside the background task's 2 s.
    private func saveFrames() {
        guard let frameStore else { return }
        for (id, host) in hosts where liveTabs.contains(id) {
            guard let key = hostFrameKeys[id] else { continue }
            host.model.captureSnapshot()
            if let frame = host.model.frameForSaving() { writeFrame(frame, to: frameStore, key: key) }
        }
    }

    /// Frames being encoded and written (`writeFrame`), by key: a tab shown
    /// again before its frame is on disk takes it from here.
    private var framesBeingWritten: [TerminalFrameKey: UIImage] = [:]

    /// Writes `frame` as the tab's JPEG, encoded on a utility task (as
    /// `TerminalModel.saveFrameSoon` does), not on the main thread: one
    /// encode per live tab going to the background, one per cooled tab. The
    /// ticket is taken now, so a later frame or a removal wins over this one.
    private func writeFrame(_ frame: UIImage, to store: TerminalFrameStore, key: TerminalFrameKey) {
        let ticket = store.ticket(for: key)
        let stamp = frameStamp(macID: key.macID)
        framesBeingWritten[key] = frame
        Task.detached(priority: .utility) { [weak self] in
            if let data = frame.jpegData(compressionQuality: 0.7) { store.save(data, for: key, ticket: ticket, stamp: stamp) }
            await self?.frameWritten(frame, key: key)
        }
    }

    private func frameWritten(_ frame: UIImage, key: TerminalFrameKey) {
        guard framesBeingWritten[key] === frame else { return }
        framesBeingWritten[key] = nil
    }

    /// The tab's slot, made on first read (not observed state itself).
    private func slot(for id: String, host: TerminalTabHost) -> TerminalTabSlot {
        if let slot = slots[id] {
            if slot.host !== host { slot.host = host }
            return slot
        }
        let slot = TerminalTabSlot(host: host)
        slots[id] = slot
        return slot
    }

    /// Live data changed (the workspace tree, a Mac's data): tabs still on a
    /// placeholder get their live session now, in the page already shown.
    func liveDataChanged() {
        guard sessionProvider != nil else { return }
        for id in upgrade.upgradable(hasLiveSession: { [weak self] id in self?.canGoLive(id) ?? false }) {
            guard let place = placeholderTabs[id] else { continue }
            // The workspace as it is now (tabs opened or closed since).
            let workspace = workspaceLookup?(place.workspace.id) ?? place.workspace
            let tab = workspace.tabs.first { $0.id == id } ?? place.tab
            let host = host(for: tab, in: workspace)
            if liveTabs.contains(id) {
                _ = slot(for: id, host: host)
                warmLog.info("terminal tab \(id, privacy: .public) moved from the placeholder to its live session")
            }
        }
    }

    /// The current copy of a workspace (its tabs), for `liveDataChanged`.
    var workspaceLookup: (@MainActor (String) -> Workspace?)?

    /// Whether the tab would get a live session now (the tree lists its surface).
    /// Whether a Mac's link is up (nil: no links to wait on).
    var macLinkUp: (@MainActor (_ macID: String) -> Bool)?
    private var missingTabs = MissingGrace<String>()
    var hasLiveSession: (@MainActor (_ tabID: String, _ macID: String?) -> Bool)?

    private func canGoLive(_ id: String) -> Bool {
        hasLiveSession?(id, placeholderTabs[id]?.workspace.macID) ?? false
    }
    private var feeds: [String: Task<Void, Never>] = [:]
    /// Live mode: a session on the Mac for a terminal tab (a daemon surface),
    /// or nil while there is none yet (the tab then shows "Connecting…").
    var reconnect: (@MainActor (String) -> Void)?
    var sessionProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any TerminalSession)?)?
    /// Live mode: a session that only draws a tab's card frame and never claims a size
    /// (`TerminalPreviewSweeper`). Nil: no frames are drawn ahead.
    var previewSessionProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any TerminalSession)?)?
    /// Live mode: the Mac's screen as text for a tab's grid card (D5).
    var screenTextProvider: (@MainActor (WorkspaceTab, _ macID: String?) async -> String?)?
    /// When each card's screen text is asked for.
    private var screenTextRefresh = TerminalCardScreenRefresh()
    /// The order the asks go out, one read at a time for the app (`TerminalCardScreenQueue`).
    private var screenQueue = TerminalCardScreenQueue<String>()
    /// What each waiting ask is for.
    private var screenAsks: [String: (tab: WorkspaceTab, gridOpening: Bool, live: Bool)] = [:]
    /// Cards the grid built since it last opened: each asks once (`card(for:in:)`).
    private var cardsBuilt: Set<String> = []
    /// Reads of the Mac's screen sent since launch, and the most out at once (tests).
    private(set) var screenReadsSent = 0
    private(set) var screenReadsOutAtOnce = 0
    private var screenReadsOut = 0
    /// Live mode: Files and Links previews from the Mac.
    var artifactSourceProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any ArtifactSource)?)?
    /// Live mode: uploads a terminal attachment to the Mac, returning its path there.
    /// Voice mode's source for a tab's terminal (its agent's Feed events in, typed prompts out).
    var voiceSourceProvider: (@MainActor (WorkspaceTab, Workspace, TerminalModel) -> (any AgentVoiceSource)?)?
    var uploaderProvider: (@MainActor (WorkspaceTab, _ macID: String) -> AttachmentUploads.Uploader?)?
    #if DEBUG
    /// DEBUG (`ws-terminal-states`): the kept frame a host built with none of its own starts with.
    var demoLastFrame: UIImage?
    /// DEBUG (`ws-terminal-states`): the link state every new host holds from its first frame.
    var demoConnection: TerminalConnectionState?
    /// DEBUG (`ws-terminal-tabs`): a tab's own link state, over `demoConnection`.
    var demoConnections: [String: TerminalConnectionState] = [:]
    #endif
    /// DEBUG mock mode (Settings → Developer → Mock): tabs with no live
    /// session run the scripted mock. Ignored outside DEBUG builds.
    var mockDataEnabled = false
    /// The App Review demo account (its terminals open ready for typing).
    var reviewDemo = false
    /// The workspace's Mac, for the connecting placeholder's label.
    var macName: (@MainActor (Workspace) -> String?)?
    /// Opens Connected Devices for a live terminal of a Mac (its session, its Mac).
    var showConnectedDevices: (@MainActor (DaemonTerminalSession, _ macID: String) -> Void)?

    private func host(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalTabHost {
        let key = frameKey(for: tab, in: workspace)
        // Another Mac's tab with the same id: its host (and its attach) goes, and
        // this tab builds its own on its own Mac.
        if hosts[tab.id] != nil, let owner = hostMacs[tab.id], owner != workspace.macID {
            warmLog.info("terminal tab \(tab.id, privacy: .public) now shows another Mac's tab: new host")
            release(tab.id)
        }
        if hosts[tab.id] != nil, hostFrameKeys[tab.id]?.accountID != key?.accountID {
            warmLog.info("terminal tab \(tab.id, privacy: .public) changed account: new host")
            release(tab.id)
        }
        // A placeholder (or mock) host built before live data arrived (no
        // coordinator or no tree yet) is replaced once the tab has a live session.
        if let host = hosts[tab.id], liveTabs.contains(tab.id) || sessionProvider == nil { return host }
        // Closed tabs release their surface.
        let open = Set(workspace.tabs.map(\.id))
        // A tab missing from one publish (a reconnect resyncs in pieces) keeps its host: scrollback
        // place, focus and sheets. It goes once it stays missing on a connected Mac.
        let mine = workspaceOwner.filter { $0.value == workspace.id }.map(\.key)
        let linkUp = macLinkUp?(workspace.macID) ?? true
        for id in missingTabs.expired(held: mine, present: open, linkUp: linkUp) {
            // Its Mac attach goes too: a closed tab's session kept waiting to
            // reattach after the next drop (V5-5).
            release(id)
            slots[id] = nil
            cardViews[id] = nil
        }
        // A session a touch started ahead (`attachAhead`) is adopted, its replay already here.
        // A tab opened here before its Mac made it has no terminal on the Mac to attach to yet.
        let live = tab.isProvisional ? nil
            : ahead.take(AheadKey(macID: workspace.macID, tabID: tab.id)) ?? sessionProvider?(tab, workspace.macID)
        if let host = hosts[tab.id], live == nil { return host }
        if live != nil { liveTabs.insert(tab.id) }
        // A placeholder replaced by the live session: its frame carries over,
        // and it stops.
        let previous = hosts[tab.id]
        previous?.model.session.stop()
        // A live tab never builds the mock: without a session it shows the
        // honest connecting placeholder (TerminalSessionChoice).
        let mock = mockDataEnabled && live == nil && sessionProvider == nil
        let session = TerminalSessionChoice.session(live: live, mockDataEnabled: mock, reviewDemo: mock && reviewDemo,
                                                    macName: macName?(workspace), programName: tab.title,
                                                    buffersInput: tab.isProvisional,
                                                    hold: (DaemonTerminalSession.inputHoldLimit, DaemonTerminalSession.inputHoldBytes))
        let artifacts = live == nil ? nil : artifactSourceProvider?(tab, workspace.macID)
        let model = TerminalModel(
            session: session,
            artifactSource: artifacts ?? TerminalSessionChoice.fallbackArtifactSource(mockDataEnabled: mock),
            title: tab.title
        )
        model.hostMacID = workspace.macID
        #if DEBUG
        if let state = demoConnections[tab.id] ?? demoConnection { model.demoConnection(state) }
        #endif
        model.reconnect = { [weak self, weak session] in
            self?.reconnect?(workspace.macID)
            // The person's Retry: an attach still waiting on a silent link is dropped for a new one.
            (session as? DaemonTerminalSession)?.retryNow()
            self?.liveDataChanged()
        }
        // A placeholder's composer sends attachments too: it is the same composer, whole from
        // the first frame (the upload goes over the Mac's link, as the live page's does).
        model.uploader = uploaderProvider?(tab, workspace.macID)
        model.voiceSource = voiceSourceProvider?(tab, workspace, model)
        // The page shown already keeps opening links where it did (R1-0 swaps the host in place).
        model.linkOpener = previous?.model.linkOpener
        // The draft survives the rebuild (a reconnect replaces the host) and the app's restart.
        let draftKey = ComposerDraftStore.key(macID: workspace.macID, tabID: tab.id)
        // What was typed into a tab opened here before its Mac made it (keys, and composer sends,
        // which a waiting session keeps as keys) goes to the Mac's terminal, sent, not put back.
        if live != nil, let previous, let waiting = previous.model.session as? PendingTerminalSession {
            if waiting.buffersInput {
                model.sendOnceAttached(waiting.takeBuffered())
                previous.model.forgetHeldSend()
            } else {
                // A tab of the Mac's whose page came before its session (a cold launch, the
                // Mac's tree still coming): its key row and composer took input like a live
                // page's, and what was typed goes to the Mac's terminal as keys typed while it
                // attaches do, only within the same hold (never a command long after it was
                // typed, D5); else the page says "not sent".
                model.takeOverTyped(from: previous.model)
            }
        }
        if let previous { model.adoptComposer(from: previous.model) }
        model.restoreDraft(drafts?.text(for: draftKey))
        model.onDraftChange = { [weak self, weak model] in
            guard let model else { return }
            self?.drafts?.save(model.draftToKeep, for: draftKey)
        }
        // The placeholder's page carries over only through the frame gate: a
        // still of its never-attached surface is a blank page (`TerminalFrameKeep`).
        var frame = key.flatMap { lastFrames.removeValue(forKey: $0) ?? framesBeingWritten[$0] } ?? previous?.model.frameToKeep()
        keptFrameStamps[tab.id] = nil
        if frame == nil, let key, let frameStore {
            let stamp = frameStamp(macID: key.macID)
            if let data = frameStore.load(key, stamp: stamp) {
                frame = UIImage(data: data)
                keptFrameStamps[tab.id] = stamp
            }
        }
        #if DEBUG
        // The terminal state demos (`ws-terminal-states`): the page as a cold launch keeps it.
        if frame == nil { frame = demoLastFrame }
        #endif
        model.restoreLastFrame(frame)
        if live != nil, let frameStore, let key {
            // The next cold launch shows what was on screen last (R2-5), not
            // the frame from the last time the app went to the background.
            model.frameSaver = { [weak self] in
                let ticket = frameStore.ticket(for: key)
                let stamp = self?.frameStamp(macID: key.macID)
                return { image in
                    if let data = image.jpegData(compressionQuality: 0.7) { frameStore.save(data, for: key, ticket: ticket, stamp: stamp) }
                }
            }
        }
        model.setAppActive(appActive)
        model.setAppObscured(appObscured)
        let host = TerminalTabHost(model: model)
        // Made for a card while the grid shows (its tab had no host as the grid opened): the page
        // made as that card opens fades its dock in and keeps its card's text until its rows are
        // drawn, as one whose host was there when the grid opened (`overviewWillAppear(inactive:)`).
        if gridHasScreen { host.zoomDock(.gridOpens) }
        // A cooled tab's reader goes back to their rows (a live host only: a
        // placeholder never draws them and keeps the place for the live one).
        if live != nil, let place = scrollPlaces.removeValue(forKey: tab.id) { host.restoreScrollPlace(place) }
        hosts[tab.id] = host
        hostFrameKeys[tab.id] = key
        frameLifecycle.hostBuilt(tabID: tab.id)
        upgrade.built(tabID: tab.id, workspaceID: workspace.id, live: live != nil)
        placeholderTabs[tab.id] = live == nil ? (tab, workspace) : nil
        if let slot = slots[tab.id] { slot.host = host }
        noticeModel(tab.id).model = model
        watchReattach(tab.id, model: model)
        workspaceOwner[tab.id] = workspace.id
        hostMacs[tab.id] = workspace.macID
        return host
    }

    /// A tab opened here before its Mac made it is now the Mac's `tab`: everything kept under the
    /// local id moves to the Mac's id (the same host, so the page and its composer stay as they
    /// are), then the tab attaches like any placeholder host does: the live session replaces the
    /// placeholder's in place (`slots`), and what was typed goes to it.
    func rebind(from provisionalID: String, to tab: WorkspaceTab, in workspace: Workspace) {
        let id = tab.id
        // The Mac's tab can have a host of its own already: the list shows the Mac's tab as soon as
        // the local one stops waiting, and its card is prepared then, on the Mac's session. The
        // local tab's page is the one on screen, so that host goes and the local host takes the id.
        // Kept, the local host stood under an id marked live: its "Connecting…" page was never
        // offered the Mac's session, nothing attached, and Retry had nothing to retry (Aziz,
        // 2026-12-03: "why can't I connect to a terminal from my build rn").
        if provisionalID != id, hosts[provisionalID] != nil, let early = hosts.removeValue(forKey: id) {
            early.model.session.stop()
            liveTabs.remove(id)
            stopWatching(id)
            cardViews[id] = nil
            warmLog.info("terminal tab \(id, privacy: .public) had a host before its local tab \(provisionalID, privacy: .public) took it over: dropped")
        }
        guard provisionalID != id, moveHost(from: provisionalID, to: id, in: workspace) != nil else { return }
        // Not live yet: the next host lookup offers it the Mac's session (none in mock mode, where
        // the scripted shell it already runs stays). A Mac tree that does not list the tab yet
        // leaves it a placeholder under the Mac's id, offered its session on each live-data change.
        upgrade.built(tabID: id, workspaceID: workspace.id, live: false)
        placeholderTabs[id] = (tab, workspace)
        _ = self.host(for: tab, in: workspace)
    }

    /// The Mac's terminal under `oldID` is now `tab` (its daemon restarted and numbered its surfaces
    /// again): the live host moves to `tab`'s id as it is. Its session follows the terminal by id
    /// (`resolve-terminal`), so the page, its key row and first responder, its composer, a send or
    /// an upload under way and its draft all stay; no second session is made for the new id.
    func sameTerminal(from oldID: String, to tab: WorkspaceTab, in workspace: Workspace) {
        let id = tab.id
        // Only a live page moves: a placeholder has no session of the Mac's terminal to keep.
        guard oldID != id, hosts[oldID] != nil, liveTabs.contains(oldID), hostMacs[oldID] == workspace.macID else { return }
        // A host made for the new id before the move was known (its card): the page on screen stays.
        if let early = hosts.removeValue(forKey: id) {
            early.model.session.stop()
            stopWatching(id)
            cardViews[id] = nil
            warmLog.info("terminal tab \(id, privacy: .public) had a host before the terminal of \(oldID, privacy: .public) took it over: dropped")
        }
        guard let host = moveHost(from: oldID, to: id, in: workspace) else { return }
        // The next upload asks the Mac for the tab's folder by its id of now (one under way goes on).
        host.model.uploader = uploaderProvider?(tab, workspace.macID)
        liveTabs.remove(oldID)
        liveTabs.insert(id)
        if let place = scrollPlaces.removeValue(forKey: oldID) { scrollPlaces[id] = place }
        upgrade.built(tabID: id, workspaceID: workspace.id, live: true)
        warmLog.notice("terminal tab \(oldID, privacy: .public) is now \(id, privacy: .public): the same terminal, its page stays")
    }

    /// Moves everything kept under tab `oldID` to `id`: the host itself, so the page, its composer
    /// and its draft stay as they are. Nil when `oldID` has no host.
    @discardableResult
    private func moveHost(from oldID: String, to id: String, in workspace: Workspace) -> TerminalTabHost? {
        let provisionalID = oldID
        guard let host = hosts.removeValue(forKey: provisionalID) else { return nil }
        hosts[id] = host
        if let key = hostFrameKeys.removeValue(forKey: provisionalID) { hostFrameKeys[id] = key }
        if let slot = slots.removeValue(forKey: provisionalID) { slots[id] = slot }
        if let owner = workspaceOwner.removeValue(forKey: provisionalID) { workspaceOwner[id] = owner }
        if let mac = hostMacs.removeValue(forKey: provisionalID) { hostMacs[id] = mac }
        cardViews[provisionalID] = nil
        if warm.contains(provisionalID) {
            warm.remove(provisionalID)
            for cooled in warm.touch(id) { cool(cooled) }
        }
        stopWatching(provisionalID)
        indicators[provisionalID] = nil
        noticeModels[provisionalID]?.model = nil
        noticeModel(id).model = host.model
        watchReattach(id, model: host.model)
        placeholderTabs[provisionalID] = nil
        upgrade.removed(tabID: provisionalID)
        // The draft is kept under the Mac's tab from now on.
        let draftKey = ComposerDraftStore.key(macID: workspace.macID, tabID: id)
        drafts?.save(host.model.draftToKeep, for: draftKey)
        drafts?.clear(ComposerDraftStore.key(macID: workspace.macID, tabID: provisionalID))
        host.model.onDraftChange = { [weak self, weak model = host.model] in
            guard let model else { return }
            self?.drafts?.save(model.draftToKeep, for: draftKey)
        }
        return host
    }

    func unsentText(for id: String) -> String? {
        guard let draft = hosts[id]?.model.draftToKeep, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return draft
    }

    /// The Mac closed the tab: its host goes at once (its session stops: the size claim is
    /// released, the attach, liveness and reattach end), with its kept draft.
    func tabClosed(_ id: String) {
        if let macID = hostMacs[id] { drafts?.clear(ComposerDraftStore.key(macID: macID, tabID: id)) }
        release(id)
        slots[id] = nil
        cardViews[id] = nil
    }

    /// Drops a tab's host: its Mac attach stops, its frames go.
    private func release(_ id: String) {
        let key = hostFrameKeys.removeValue(forKey: id)
        let mac = hostMacs[id]
        hosts.removeValue(forKey: id)?.model.session.stop()
        cardViews[id] = nil
        stopWatching(id)
        indicators[id] = nil
        noticeModels[id]?.model = nil
        workspaceOwner[id] = nil
        hostMacs[id] = nil
        liveTabs.remove(id)
        warm.remove(id)
        scrollPlaces[id] = nil
        frameLifecycle.release(tabID: id, hostFrameKey: key) { frameKey in
            lastFrames[frameKey] = nil
            framesBeingWritten[frameKey] = nil
            frameStore?.remove(frameKey)
        }
        upgrade.removed(tabID: id)
        placeholderTabs[id] = nil
        screenQueue.remove(id)
        screenAsks[id] = nil
        // Only the released host's Mac: another Mac's tab with the same id may have just started one.
        ahead.letGo { $0.tabID == id && (mac == nil || $0.macID == mac) }
    }

    /// Tabs last shown with an ended shell (``page(for:in:context:)``).
    private var endedShells: Set<String> = []

    /// Drops every host (another account or live data stopped).
    func reset() {
        ahead.reset()
        endedShells = []
        for id in Array(feeds.keys) { stopWatching(id) }
        indicators = [:]
        for box in noticeModels.values { box.model = nil }
        // Each session releases its size on the Mac before its channel closes.
        for host in hosts.values { host.model.session.stop() }
        hosts = [:]
        slots = [:]
        cardViews = [:]
        upgrade.reset()
        placeholderTabs = [:]
        workspaceOwner = [:]
        hostMacs = [:]
        hostFrameKeys = [:]
        frameLifecycle.reset()
        liveTabs = []
        warm = TerminalWarmSet(limit: Self.warmLimit)
        lastFrames = [:]
        scrollPlaces = [:]
        framesBeingWritten = [:]
        screenQueue.reset()
        screenAsks = [:]
        cardsBuilt = []
        keptFrameStamps = [:]
        previewSweeper.stop()
        outputSeenAt = [:]
        cardsOnGrid = []
        frameDates = [:]
    }

    func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView {
        // Restart Shell Here keeps the tab id: its attach to the dead shell ended for good,
        // so a tab that is live again gets a fresh host (and a fresh attach).
        if tab.hasEndedShell {
            endedShells.insert(tab.id)
        } else if endedShells.remove(tab.id) != nil {
            cool(tab.id)
            // A new shell: the old one's scrollback is not its own.
            scrollPlaces[tab.id] = nil
        }
        let host = host(for: tab, in: workspace)
        // A live host was already here: an attach started ahead for it is not needed.
        ahead.letGo(AheadKey(macID: workspace.macID, tabID: tab.id))
        for id in warm.touch(tab.id) { cool(id) }
        let slot = slot(for: tab.id, host: host)
        // A web link that opens on the Mac opens beside the terminal, in this workspace (the Mac's
        // Cmd-click); a public page opens on this iPhone (TerminalLinkRoute).
        host.model.linkOpener = context.openLink
        // The Mac says the shell ended: its words in the top toast, no card over the screen.
        // Set only on a change: a set of an observed property during the body asks for another pass.
        if host.model.shellEnded != context.shellEnded || (host.model.restartShell == nil) != (context.restartShell == nil) {
            host.model.restartShell = context.restartShell
            host.model.shellEnded = context.shellEnded
        }
        return AnyView(TerminalTabSlotPage(slot: slot, insets: context.safeAreaInsets, isInteractive: context.isInteractive,
                                           isCovered: context.isCovered, isNeighbour: context.isNeighbour))
    }

    /// Releases a tab that fell out of the warm set: its Mac attach and its
    /// Ghostty surface go, its last frame stays for the card and for the page
    /// when it is shown again (a new host, attached in the background).
    private func cool(_ id: String) {
        guard let host = hosts.removeValue(forKey: id) else { return }
        let key = hostFrameKeys.removeValue(forKey: id)
        if let key { frameLifecycle.cooled(tabID: id, frameKey: key) }
        // The page as it is now (not only a grid-card snapshot, which a tab never
        // shown in the grid lacks): its next host shows it at once while it attaches.
        // A tab cooled before it drew the Mac's output keeps the cached frame it
        // had; its blank page never goes over it, in memory or on disk.
        // Its frame waits on disk: the live page is written now, and a frame it was given is
        // usually its file already (`host(for:in:)`). Memory holds it only when it is not on
        // disk: no frame store, or a frame handed over from a placeholder whose save has not
        // landed (written to disk only after live output, so a blank page never goes there).
        var frameState = "none"
        if let key, let frame = host.model.frameToKeep() {
            if let frameStore, host.model.drewLiveOutput {
                writeFrame(frame, to: frameStore, key: key)
                frameState = "on disk"
            } else if let frameStore, frameStore.has(key, stamp: frameStamp(macID: key.macID)) {
                frameState = "on disk"
            } else {
                lastFrames[key] = frame
                frameState = "in memory"
            }
        }
        // Where the reader was, for the next host (nil: following the prompt,
        // or a full-screen app). A live host only: a placeholder's page drew
        // nothing of the Mac's and leaves a place it was not given alone.
        var placeState = "follows"
        if liveTabs.contains(id) {
            scrollPlaces[id] = host.scrollPlace()
            if let place = scrollPlaces[id] { placeState = "\(place.rowsFromEnd) rows from the end" }
        }
        slots[id] = nil
        cardViews[id] = nil
        upgrade.removed(tabID: id)
        placeholderTabs[id] = nil
        host.model.session.stop()
        stopWatching(id)
        noticeModels[id]?.model = nil
        liveTabs.remove(id)
        warmLog.info("terminal tab \(id, privacy: .public) cooled (warm set of \(Self.warmLimit, privacy: .public)), last frame \(frameState, privacy: .public), reader \(placeState, privacy: .public)")
    }

    // MARK: Reattach indicator (design/terminal P5)

    /// The tab's indicator, made on first read and kept, so the tab list
    /// that read it observes it before the tab's host exists. Not observed
    /// state itself: making one during a view update notifies nothing.
    private func indicator(_ id: String) -> ReattachIndicator<ContinuousClock> {
        if let indicator = indicators[id] { return indicator }
        // The pill says "Reattaching…" only once an outage lasted the shared quiet bound (10 s):
        // it has nothing to tap, so a blip changes nothing on screen. The page's top toast says
        // it sooner, after the link's grace, with Retry (`TerminalModel.linkGrace`).
        let indicator = ReattachIndicator(clock: ContinuousClock(), delay: QuietStatusGate.threshold)
        indicators[id] = indicator
        return indicator
    }

    /// Feeds the tab's indicator from its host model's connection state.
    private func watchReattach(_ id: String, model: TerminalModel) {
        stopWatching(id)
        let indicator = indicator(id)
        feeds[id] = Task { [weak indicator, model] in
            // Polling is the iOS 18-compatible equivalent of Swift Observation's
            // iOS 26 AsyncSequence adapter. It preserves the same visible state
            // transitions on every supported OS.
            while !Task.isCancelled {
                guard let indicator else { return }
                let state = model.connectionState
                if case .offline = state { indicator.update(offline: true) }
                else {
                    indicator.update(offline: false)
                    let reattaching: Bool
                    if case .reattaching = state { reattaching = true } else { reattaching = false }
                    indicator.update(reattaching: reattaching)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// The host went away (closed or cooled). A cooled tab's next host feeds
    /// the same indicator again.
    private func stopWatching(_ id: String) {
        feeds.removeValue(forKey: id)?.cancel()
        indicators[id]?.cancel()
    }

    /// A read (no host is created): the tab's pill says "Reattaching…" while
    /// its reattach has lasted `QuietStatusGate.threshold` or more.
    func statusSubtitle(for tab: WorkspaceTab) -> String? {
        let indicator = indicator(tab.id)
        if indicator.isOffline { return "Mac offline" }
        return indicator.isShown ? "Reattaching…" : nil
    }

    /// A read (no host is created): what the tab's page says in the workspace's top toast.
    func pageNotice(for tab: WorkspaceTab) -> PageNotice? {
        noticeModel(tab.id).model?.pageNotice
    }

    private func noticeModel(_ id: String) -> TerminalNoticeModel {
        if let box = noticeModels[id] { return box }
        let box = TerminalNoticeModel()
        noticeModels[id] = box
        return box
    }

    /// A read (no host is created): the open page's own background, else its Mac's theme.
    func pageBackground(for tab: WorkspaceTab, in workspace: Workspace) -> Color? {
        Color(uiColor: hosts[tab.id]?.model.pageBackground ?? TerminalModel.pageBackground(macID: workspace.macID))
    }

    func focusInput(for tab: WorkspaceTab, in workspace: Workspace) {
        host(for: tab, in: workspace).model.focusComposer()
    }

    func draft(_ text: String, for tab: WorkspaceTab, in workspace: Workspace) {
        let model = host(for: tab, in: workspace).model
        model.composerText = text
        model.focusComposer()
    }

    /// Each tab's card view, made once per slot: a card body is a lookup.
    private var cardViews: [String: (slot: ObjectIdentifier, view: AnyView)] = [:]

    func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView {
        if let slot = slots[tab.id], let cached = cardViews[tab.id], cached.slot == ObjectIdentifier(slot),
           hostMacs[tab.id] == workspace.macID {
            cardBuilt(tab)
            return cached.view
        }
        // A card shown before its tab was prepared (or after its slot was
        // cooled): its host and slot are made now, once.
        let host = host(for: tab, in: workspace)
        let slot = slot(for: tab.id, host: host)
        // A new host (first card, or after a cool or a Mac swap) asks again.
        cardsBuilt.remove(tab.id)
        cardBuilt(tab)
        return cardView(tab.id, slot: slot)
    }

    /// The grid built `tab`'s card (it nears the screen): a card with no frame asks for the
    /// Mac's screen ahead of cards the grid has not built, once per grid opening, after this
    /// view update (nothing observed changes here).
    private func cardBuilt(_ tab: WorkspaceTab) {
        cardsOnGrid.insert(tab.id)
        guard cardsBuilt.insert(tab.id).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self, let model = self.hosts[tab.id]?.model else { return }
            self.refreshScreenText(for: tab, model: model, rank: .card)
        }
    }

    func prepareCard(for tab: WorkspaceTab, in workspace: Workspace) {
        let host = host(for: tab, in: workspace)
        _ = cardView(tab.id, slot: slot(for: tab.id, host: host))
        refreshScreenText(for: tab, model: host.model, rank: .prepared)
    }

    private func cardView(_ id: String, slot: TerminalTabSlot) -> AnyView {
        if let cached = cardViews[id], cached.slot == ObjectIdentifier(slot) { return cached.view }
        let view = AnyView(TerminalTabSlotCard(slot: slot, insets: EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)))
        cardViews[id] = (ObjectIdentifier(slot), view)
        return view
    }

    /// A tab with no frame of its page shows the Mac's screen as text in its card (D5), until a
    /// frame exists. The read is asked for when the grid builds the card, whenever the grid
    /// opens, and when the Mac drew output while the grid shows (`live`); asks go out one at a
    /// time for the app, a built card's first (`TerminalCardScreenQueue`), each at most every 3 s
    /// per tab and again after a read that brought nothing (`TerminalCardScreenRefresh`). A tab
    /// with a frame is never read (the frame is the card), nor a tab the Mac parked (a read
    /// would start its shell).
    private func refreshScreenText(for tab: WorkspaceTab, model: TerminalModel, gridOpening: Bool = false, live: Bool = false,
                                   rank: TerminalCardScreenQueue<String>.Rank = .grid) {
        guard screenTextProvider != nil, live || !model.pageStarted else { return }
        guard screenQueue.ask(tab.id, rank: rank, facts: screenFacts(tab.id, tab: tab)) else { return }
        let waiting = screenAsks[tab.id]
        screenAsks[tab.id] = (tab, gridOpening || waiting?.gridOpening == true, live || waiting?.live == true)
        sendNextScreenRead()
    }

    /// Whether `id`'s screen is read at all, as the tab and its host are now.
    private func screenFacts(_ id: String, tab: WorkspaceTab? = nil) -> TerminalCardScreenQueue<String>.Facts {
        let now = workspaceOwner[id].flatMap { workspaceLookup?($0) }?.tabs.first { $0.id == id } ?? tab ?? screenAsks[id]?.tab
        guard let model = hosts[id]?.model else { return .init(parked: true, hasFrame: true) }
        let fits = TerminalCardFrameFit.fits(frameWidth: model.cardFramePageWidth, started: model.pageStarted,
                                             pageWidth: pageWidthNow() ?? model.cardFramePageWidth ?? 0)
        return .init(parked: now?.isParked == true, hasFrame: fits)
    }

    /// The width a page has now: what TabsKit last laid a terminal's page out at
    /// (`cardContentOffset`), else the app's window (a page is laid out full screen).
    var pageWidth: CGFloat?
    private func pageWidthNow() -> CGFloat? {
        if let pageWidth { return pageWidth }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            if let window = scene.keyWindow { return window.bounds.width }
        }
        return nil
    }

    /// The stamp each host's kept frame was read from disk under.
    private var keptFrameStamps: [String: TerminalFrameStamp] = [:]

    /// A tab not opened in this launch whose kept frame is no longer how its page is drawn
    /// (the font size changed, or its Mac's theme arrived after the host was built with the
    /// last known one) lets it go, and takes the frame on disk when that one is.
    private func revalidateKeptFrame(_ id: String) {
        guard let model = hosts[id]?.model, !model.pageStarted, let key = hostFrameKeys[id], let frameStore else { return }
        let stamp = frameStamp(macID: key.macID)
        if let loaded = keptFrameStamps[id] {
            guard loaded != stamp else { return }
            keptFrameStamps[id] = nil
            frameDates[id] = nil
            model.dropKeptFrame()
        }
        guard model.snapshot == nil, let data = frameStore.load(key, stamp: stamp), let image = UIImage(data: data) else { return }
        keptFrameStamps[id] = stamp
        model.restoreLastFrame(image)
    }

    /// Sends the next read when none is out.
    private func sendNextScreenRead() {
        guard let provider = screenTextProvider else { return }
        while true {
            let next = screenQueue.next { [self] id in screenFacts(id) }
            for id in next.dropped { screenAsks[id] = nil }
            guard let id = next.send else { return }
            let ask = screenAsks.removeValue(forKey: id)
            guard let ask, let model = hosts[id]?.model,
                  let request = screenTextRefresh.begin(id, now: Date(), gridOpening: ask.gridOpening,
                                                        interval: ask.live ? TerminalCardLiveRefresh.screenTextInterval
                                                            : TerminalCardScreenRefresh.interval)
            else {
                // Asked for a moment ago (the throttle), or its host went: nothing is sent. The
                // grid's own refresh asks again when it is due.
                screenQueue.finished(id)
                if ask?.live == true {
                    liveRefresh.readAgain(id, now: CACurrentMediaTime())
                    wakeLiveRefresh()
                }
                continue
            }
            let tab = ask.tab, live = ask.live
            let macID = hostMacs[id]
            // Output before this read is in its reply.
            liveRefresh.reading(id)
            screenReadsSent += 1
            screenReadsOut += 1
            screenReadsOutAtOnce = max(screenReadsOutAtOnce, screenReadsOut)
            Task { @MainActor [weak self, weak model] in
                let text = await provider(tab, macID)
                guard let self else { return }
                self.screenReadsOut -= 1
                self.screenQueue.finished(id)
                defer { self.sendNextScreenRead() }
                guard let text else {
                    self.screenTextRefresh.failed(id, request: request)
                    if live {
                        self.liveRefresh.readAgain(id, now: CACurrentMediaTime())
                        self.wakeLiveRefresh()
                    }
                    return
                }
                // A slower older reply never replaces a newer card text (A6).
                guard self.screenTextRefresh.finished(id, request: request) else { return }
                guard let model else { return }
                // Unchanged text is only re-dated (still the Mac's screen now), so
                // an unchanged card is not redrawn every second (r13 review).
                if model.cardScreenText != text { model.cardScreenText = text } else if live { model.confirmCardScreenText() }
            }
            return
        }
    }

    func overviewWillAppear(active tab: WorkspaceTab) {
        gridActiveTab = tab.id
        hosts[tab.id]?.prepareCard()
    }

    func refreshCardStill(for tab: WorkspaceTab) {
        // Only a page still in a window has a frame to copy; one off screen keeps its still.
        guard let model = hosts[tab.id]?.model, model.canCaptureCard, model.cardIsBehind else { return }
        model.refreshCardSnapshot()
    }

    func overviewWillAppear(inactive tabs: [WorkspaceTab]) {
        // A tab whose card was never built has no host yet: its card asks
        // when the grid builds it.
        // Only a card with no frame asks, and the asks go out one at a time, the cards the
        // grid builds first (before: every terminal asked at once, on a channel each).
        cardsBuilt = []
        for tab in tabs { revalidateKeptFrame(tab.id) }
        for tab in tabs { if let model = hosts[tab.id]?.model { refreshScreenText(for: tab, model: model, gridOpening: true) } }
        // Their pages' docks go too: a card opened from the grid lands on a page whose dock
        // fades in, not one that has it whole in the landing's frame (`TerminalZoomDock`).
        for tab in tabs { hosts[tab.id]?.zoomDock(.gridOpens) }
        gridHasScreen = true
    }

    /// The tab grid has the screen (from `overviewWillAppear` until a page covers it).
    private var gridHasScreen = false

    // MARK: Cards while the grid shows (full verify D6, T-TABS-01)

    private var liveRefresh = TerminalCardLiveRefresh()
    private var liveRefreshTask: Task<Void, Never>?
    /// The workspace's terminal tabs as they are now, while the grid shows.
    private var gridTabs: (@MainActor () -> [WorkspaceTab])?
    /// Sources told of the Mac's terminal output (`observeOutput`).
    private var outputObservers: [(owner: Weak, handler: @MainActor (String?, String) -> Void)] = []
    private struct Weak { weak var object: AnyObject? }

    // MARK: Frames drawn ahead

    /// The tab whose page the grid opened over.
    private var gridActiveTab: String?
    private var gridLeaving = false
    private var gridScrolling = false
    /// Cards the grid built while it shows (it builds them as they near the screen): their
    /// frames are drawn first. `cardsBuilt` starts over as the grid opens, after its first cards.
    private var cardsOnGrid: Set<String> = []
    /// The scene is active (`sceneActiveChanged`).
    private var gridSceneActive = true
    /// When the Mac last said each terminal drew output.
    private var outputSeenAt: [String: Date] = [:]
    /// When each tab's kept frame was drawn (read from its file once).
    private var frameDates: [String: Date] = [:]
    /// Frames of terminals not opened in this launch, drawn while the grid rests.
    private lazy var previewSweeper: TerminalPreviewSweeper = {
        let sweeper = TerminalPreviewSweeper()
        sweeper.conditions = { [weak self] in
            guard let self, self.previewSessionProvider != nil else { return .init() }
            return .init(gridShown: self.gridHasScreen, scrolling: self.gridScrolling, zooming: self.gridLeaving,
                         sceneActive: self.gridSceneActive && self.appActive, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                         hot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
        }
        sweeper.tabs = { [weak self] in self?.previewTabs() ?? ([], 0) }
        sweeper.source = { [weak self] id in
            guard let self, let tab = self.gridTabs?().first(where: { $0.id == id }), let macID = self.previewMac(id),
                  let session = self.previewSessionProvider?(tab, macID) else { return nil }
            return (session, macID)
        }
        sweeper.took = { [weak self] id, image in self?.previewTook(id, image: image) }
        return sweeper
    }()

    private func previewMac(_ id: String) -> String? {
        hostMacs[id] ?? workspaceOwner[id].flatMap { workspaceLookup?($0) }?.macID
    }

    /// The grid's tabs as the sweep reads them, and the open tab's index (the page under the grid).
    private func previewTabs() -> (tabs: [TerminalPreviewSweeper.Sweep.Tab], active: Int) {
        let tabs = gridTabs?() ?? []
        let now = Date()
        let rows = tabs.map { tab -> TerminalPreviewSweeper.Sweep.Tab in
            let model = hosts[tab.id]?.model
            let capturable = tab.kind == .terminal && !tab.hasEndedShell && !tab.isProvisional && !tab.isParked
            let drawn = frameDate(tab.id)
            return .init(id: tab.id, capturable: capturable, started: model?.pageStarted == true,
                         built: cardsOnGrid.contains(tab.id), frameAge: drawn.map { max(0, now.timeIntervalSince($0)) },
                         outputSince: drawn.flatMap { drawn in outputSeenAt[tab.id].map { $0 > drawn } } ?? false)
        }
        return (rows, tabs.firstIndex { $0.id == gridActiveTab } ?? 0)
    }

    /// When the frame kept of `id`'s page was drawn; nil with none drawn as the page is now.
    private func frameDate(_ id: String) -> Date? {
        if let date = frameDates[id] { return date }
        guard let frameStore, let key = hostFrameKeys[id] ?? frameKey(surfaceID: id, macID: previewMac(id)),
              frameStore.has(key, stamp: frameStamp(macID: key.macID)) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: frameStore.url(for: key).path)
        let date = attributes?[.modificationDate] as? Date ?? .distantPast
        frameDates[id] = date
        return date
    }

    /// A frame of `id`'s page was drawn ahead: it is the tab's kept frame now, on disk for the
    /// next launch and on its card at once. A page opened meanwhile keeps its own frames.
    private func previewTook(_ id: String, image: UIImage) {
        guard let key = hostFrameKeys[id] ?? frameKey(surfaceID: id, macID: previewMac(id)) else { return }
        if let model = hosts[id]?.model {
            guard !model.pageStarted else { return }
            model.dropKeptFrame()
            model.restoreLastFrame(image)
            keptFrameStamps[id] = frameStamp(macID: key.macID)
        }
        frameDates[id] = Date()
        if let frameStore { writeFrame(image, to: frameStore, key: key) }
    }

    func overviewVisibilityChanged(_ visible: Bool, tabs: @escaping @MainActor () -> [WorkspaceTab]) {
        liveRefresh.setVisible(visible, now: CACurrentMediaTime())
        liveRefreshTask?.cancel()
        liveRefreshTask = nil
        gridTabs = visible ? tabs : nil
        gridHasScreen = visible
        if !visible {
            gridLeaving = false
            cardsOnGrid = []
        }
        wakeLiveRefresh()
        previewSweeper.wake()
        // A page covers the grid: every page has its dock (`TerminalZoomDock`).
        if !visible { for host in hosts.values { host.zoomDock(.gridCovered) } }
    }

    func overviewLeavingChanged(_ leaving: Bool) {
        // The person opened a tab: a frame being drawn ahead is given up at once.
        gridLeaving = leaving
        previewSweeper.wake()
        // Whichever page the zoom shows grows with its dock coming in; turned back, every page
        // is its card's still again.
        for host in hosts.values { host.zoomDock(leaving ? .headsToPage : .turnedBackToGrid) }
    }

    func overviewScrollingChanged(_ scrolling: Bool) {
        liveRefresh.setScrolling(scrolling, now: CACurrentMediaTime())
        wakeLiveRefresh()
        gridScrolling = scrolling
        previewSweeper.wake()
    }

    func sceneActiveChanged(_ active: Bool) {
        liveRefresh.setAppActive(active, now: CACurrentMediaTime())
        gridSceneActive = active
        previewSweeper.wake()
        if !active {
            liveRefreshTask?.cancel()
            liveRefreshTask = nil
        }
        wakeLiveRefresh()
    }

    func observeOutput(_ owner: AnyObject, _ handler: @escaping @MainActor (String?, String) -> Void) {
        outputObservers.removeAll { $0.owner.object == nil || $0.owner.object === owner }
        outputObservers.append((Weak(object: owner), handler))
    }

    /// The Mac said terminal `tabID` on `macID` drew output (`surface-output`),
    /// or (nil) that any of its terminals may have: its event stream started
    /// again, so output in between was not heard.
    func macOutput(tabID: String?, macID: String) {
        let now = CACurrentMediaTime()
        if let tabID {
            if hosts[tabID] != nil, hostMacs[tabID].map({ $0 == macID }) ?? true { liveRefresh.macOutput(tabID, now: now) }
        } else {
            for (id, mac) in hostMacs where mac == macID && hosts[id] != nil { liveRefresh.macOutput(id, now: now) }
        }
        wakeLiveRefresh()
        // A terminal with a frame drawn ahead gets a newer one (`TerminalPreviewSweep.redraw`).
        let seen = Date()
        if let tabID { outputSeenAt[tabID] = seen } else { for (id, mac) in hostMacs where mac == macID { outputSeenAt[id] = seen } }
        previewSweeper.wake()
        outputObservers.removeAll { $0.owner.object == nil }
        for observer in outputObservers { observer.handler(tabID, macID) }
    }

    /// Ticks while cards may be due: only after the Mac's output, until it
    /// has been quiet for `TerminalCardLiveRefresh.quietAfter`. A quiet grid
    /// has no timer at all.
    private func wakeLiveRefresh() {
        guard liveRefreshTask == nil, liveRefresh.wantsTicks(now: CACurrentMediaTime()) else { return }
        // A UI refresh cadence, not synchronization: each tick asks only for
        // the cards that are due (`TerminalCardLiveRefresh`).
        liveRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await ContinuousClock().sleep(for: TerminalCardLiveRefresh.tick)
                guard !Task.isCancelled, let self else { return }
                self.refreshLiveCards(self.gridTabs?() ?? [])
                if !self.liveRefresh.wantsTicks(now: CACurrentMediaTime()) {
                    self.liveRefreshTask = nil
                    return
                }
            }
        }
    }

    private func refreshLiveCards(_ tabs: [WorkspaceTab]) {
        // Only tabs whose card was built (a host exists): the grid builds the rest.
        let known = tabs.filter { hosts[$0.id] != nil }
        let states = known.compactMap { tab -> TerminalCardLiveRefresh.Tab? in
            guard let model = hosts[tab.id]?.model, !tab.hasEndedShell else { return nil }
            return TerminalCardLiveRefresh.Tab(id: tab.id, pageStarted: model.pageStarted,
                                               capturable: model.pageStarted && model.canCaptureCard, behind: model.cardIsBehind)
        }
        for action in liveRefresh.due(states, now: CACurrentMediaTime()) {
            switch action {
            case .snapshot(let id):
                hosts[id]?.model.refreshCardSnapshot()
            case .screenText(let id):
                guard let tab = known.first(where: { $0.id == id }), let model = hosts[id]?.model else { continue }
                // A live tab not attached yet shows its connecting card.
                if model.pageStarted, !model.connectionState.isAttached, model.snapshot == nil {
                    liveRefresh.readAgain(id, now: CACurrentMediaTime())
                    continue
                }
                refreshScreenText(for: tab, model: model, live: true)
            }
        }
    }

    /// The settled grid shows the active page's snapshot, placed with its
    /// bottom at the card's bottom edge like every other terminal card, so
    /// the newest rows and the prompt show (V5-6). The snapshot draws the
    /// frame Ghostty presented (`TerminalSurfaceView.presentedImage`); the
    /// render server's copy was black over the rows (round 6).
    /// `-CmuxMobileLiveActiveCard` keeps the live page (the kit's top crop) for A/B.
    func showsStaticCard(for tab: WorkspaceTab) -> Bool {
        guard !CommandLine.arguments.contains("-CmuxMobileLiveActiveCard"),
              let model = hosts[tab.id]?.model, model.pageStarted else { return false }
        return model.snapshot != nil
    }

    func cardContentOffset(for tab: WorkspaceTab, pageWidth: CGFloat, visibleHeight: CGFloat, insets: EdgeInsets) -> CGFloat {
        if pageWidth > 0, self.pageWidth != pageWidth { self.pageWidth = pageWidth }
        guard let model = hosts[tab.id]?.model else { return 0 }
        return TerminalTabCard.anchorOffset(model: model, insets: insets, pageWidth: pageWidth, visibleHeight: visibleHeight)
    }

    /// Connected Devices… of the tab on screen (voice). False when it is no Mac terminal.
    func showConnectedDevices(forTabID id: String) -> Bool {
        guard let live = hosts[id]?.model.session as? DaemonTerminalSession, let macID = hostMacs[id], let show = showConnectedDevices else { return false }
        show(live, macID)
        return true
    }

    func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction] {
        let model = host(for: tab, in: workspace).model
        // The keyboard toggle and ^C live on the key bar, and Back leaves
        // the workspace, so the menu does not repeat them (design/terminal P1).
        var actions: [TerminalTabAction] = []
        // A Mac terminal: who shows it, the size each asks for, and the Mac's sizing policy.
        if let live = model.session as? DaemonTerminalSession, let macID = hostMacs[tab.id], let show = showConnectedDevices {
            actions.append(TerminalTabAction(title: "Connected Devices…", systemImage: "laptopcomputer.and.iphone") { show(live, macID) })
        }
        return actions + [
            TerminalTabAction(title: "Files and Links", systemImage: "folder") { model.showFilesAndLinks() },
            TerminalTabAction(title: "Paste", systemImage: "doc.on.clipboard") { model.paste() },
            TerminalTabAction(title: "Find…", systemImage: "magnifyingglass") { model.showFind() },
            // The Mac's Clear Screen and Scrollback: the Mac clears the terminal, scrollback
            // included, on the Mac and every phone (`clear-history`), not a Ctrl-L to the shell.
            TerminalTabAction(title: "Clear", systemImage: "clear", isEnabled: model.canClearScreenAndScrollback) {
                model.clearScreenAndScrollback()
            },
            // The Mac's Toggle Copy Mode by touch: the cursor's row selected; vi keys
            // (Shift-Cmd-M from a hardware keyboard) or the handles move it.
            TerminalTabAction(title: "Select Text…", systemImage: "character.cursor.ibeam", isEnabled: model.canSelectText) {
                model.selectText()
            },
            TerminalTabAction(title: "Select All", systemImage: "selection.pin.in.out") { model.selectAll() },
            TerminalTabAction(title: "Send Text…", systemImage: "text.cursor", isEnabled: model.connectionState.isAttached) {
                model.showSendText()
            },
            TerminalTabAction(title: "Scroll to Top", systemImage: "arrow.up.to.line", isEnabled: !model.isTUI) { model.scrollToTop() },
            TerminalTabAction(title: "Scroll to Bottom", systemImage: "arrow.down.to.line", isEnabled: model.isScrolledUp) { model.scrollToBottom() },
        ]
    }

    /// The open terminal tab's model: voice mode reads it in every build, and DEBUG demos
    /// drive the tab through it.
    func model(forTabID id: String) -> TerminalModel? { hosts[id]?.model }

    /// The model a tab's page and card show (its slot's host; tests).
    func shownModel(forTabID id: String) -> TerminalModel? { slots[id]?.host.model }

    /// Cooled tabs' last frames held in memory, and their pixel bytes (tests).
    var framesHeldInMemory: Int { lastFrames.count }
    var frameBytesHeldInMemory: Int {
        lastFrames.values.reduce(0) { total, image in total + (image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0) }
    }
}

/// A short background task for the background release: begun before the
/// sessions release their sizes, ended after `endAfter`'s bound or when iOS
/// runs out of time, whichever is first (the size lease covers a lost release).
@MainActor
private final class SizeReleaseBackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "terminal-size-release") { [weak self] in
            // iOS calls this on the main thread; hop explicitly all the same.
            Task { @MainActor in self?.end() }
        }
    }

    func endAfter(_ bound: Duration) {
        guard id != .invalid else { return }
        // An intentional bounded delay (the release's time to reach the Mac).
        Task { @MainActor in
            try? await Task.sleep(for: bound)
            self.end()
        }
    }

    private func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// A tab's host model for its page notice, observed: set when the host is built, nil once it goes.
@MainActor
@Observable
final class TerminalNoticeModel {
    var model: TerminalModel?
}

/// The host a tab's page shows now. Observed: when a placeholder host is
/// replaced by the live one, the page on screen swaps to it (R1-0).
@MainActor
@Observable
final class TerminalTabSlot {
    var host: TerminalTabHost

    init(host: TerminalTabHost) {
        self.host = host
    }
}

struct TerminalTabSlotPage: View {
    let slot: TerminalTabSlot
    let insets: EdgeInsets
    let isInteractive: Bool
    var isCovered = false
    var isNeighbour = false
    /// The grid card's shape: the page holds its card's text as the card laid it out (`TerminalCardTextHold`).
    @Environment(\.tabsKitCardAspect) private var cardAspect

    var body: some View {
        TerminalTabPage(host: slot.host, insets: insets, isInteractive: isInteractive, isCovered: isCovered, isNeighbour: isNeighbour,
                        cardAspect: cardAspect)
            .id(ObjectIdentifier(slot.host))
    }
}

struct TerminalTabSlotCard: View {
    let slot: TerminalTabSlot
    let insets: EdgeInsets
    @Environment(\.workspaceTabCardInsets) private var pageInsets
    @Environment(\.workspaceTabCardPrefersFrame) private var prefersFrame
    @Environment(\.tabsKitCardAspect) private var cardAspect
    @Environment(\.tabsKitCardAnchored) private var kitAnchored

    var body: some View {
        TerminalTabCard(model: slot.host.model, insets: pageInsets ?? insets, prefersFrame: prefersFrame, cardAspect: cardAspect,
                        kitAnchored: kitAnchored)
            .id(ObjectIdentifier(slot.host))
    }
}
#endif
