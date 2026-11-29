#if os(iOS)
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxMobileTerminal
import CmuxMobileTransport
import CmuxMobileWorkspaces
import SwiftUI
import UIKit
import Observation
import OSLog

private let warmLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal")

/// Plugs CmuxMobileTerminal into the workspace tabs in its embedded chrome: TabsKit
/// owns the status bar area and the toolbar, the terminal's actions go into
/// the page menu, and the grid card is a snapshot of the page (no second live
/// surface). One host (model + controller) per tab. The `warmLimit` most
/// recently shown tabs keep their surface and parsed grid, so switching
/// between them needs no new surface; an older one is cooled (session
/// detached, surface released) and keeps its last rows, which its new surface
/// is fed at once: live at full opacity, scrolling and taking keys (queued for
/// the attach) while it reattaches. A warm tab is a cache, not a live stream:
/// off screen past its grace its session closes its attach
/// (`TerminalStreamGate`), and shown again it attaches once to catch up.
@MainActor
final class GhosttyTerminalTabContent: TerminalTabContent {
    /// Ghostty surfaces (parsed grids) kept across tab switches.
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
    /// What each tab's page and card show; a placeholder host is swapped for
    /// the live one in place, so a page already on screen attaches (R1-0).
    private var slots: [String: TerminalTabSlot] = [:]
    /// Tabs on a placeholder session and where they live, offered their live
    /// session on every live-data change (`liveDataChanged`).
    private var upgrade = TerminalTabUpgrade()
    private var placeholderTabs: [String: (tab: WorkspaceTab, workspace: Workspace)] = [:]
    /// Last frames kept across launches.
    var frameStore: TerminalFrameStore? = .standard {
        didSet { rowsStore = frameStore?.rows }
    }
    /// Each tab's page as last seen, as rows of text beside its frame: a host built for it
    /// feeds them to its fresh surface before the attach (`TerminalModel.takeSeed`), so the
    /// page is live at once, not a still picture (Leo, 2026-11-24: "the entire thing is
    /// somehow grayed out and I can't interact with anything at all").
    private(set) var rowsStore: TerminalFrameStore? = TerminalFrameStore.standard.rows
    /// Cooled tabs' rows while they are not on disk, or being written (``writeRows``).
    private var lastRows: [TerminalFrameKey: String] = [:]
    /// Each tab's composer draft, kept across rebuilds and launches (nil: not kept).
    var drafts: ComposerDraftStore? = .shared
    /// Where the cards read each tab's last-known picture (`TabCardSnapshots`): the store of the
    /// tabs source that shows them (`useCardPictures`), never `TabCardSnapshots.shared` behind its
    /// back, so a source with its own store (a test's, another account's) reads what it kept.
    private(set) var snapshots: TabCardSnapshots = .shared
    /// The signed-in account that owns the linked Macs. Unscoped frames are
    /// never loaded or saved when auth has not resolved to a stable ID.
    var accountUserIDProvider: (@MainActor () -> String?)?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    /// The app is in the foreground: only then does a shown terminal size
    /// its Mac terminal (PROTOCOL.md, "Terminal size claims").
    private var appActive = UIApplication.shared.applicationState != .background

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
        // A cooled tab's frame in memory is only a still for its next page: it can go.
        MemoryPressure.shared.register(self) { [weak self] in
            self?.lastFrames = [:]
            self?.lastRows = [:]
        }
    }

    private func setAppActive(_ active: Bool) {
        appActive = active
        for host in hosts.values { host.model.setAppActive(active) }
        for retry in autoRetries.values { retry.update(foreground: active) }
    }

    private func frameKey(surfaceID: String, macID: String?) -> TerminalFrameKey? {
        guard let accountID = accountUserIDProvider?(), !accountID.isEmpty,
              let macID, !macID.isEmpty else { return nil }
        return TerminalFrameKey(accountID: accountID, macID: macID, surfaceID: surfaceID)
    }

    private func frameKey(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalFrameKey? {
        frameKey(surfaceID: tab.id, macID: workspace.macID)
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
            if let rowsStore, let rows = host.model.rowsForSaving() { writeRows(rows, to: rowsStore, key: key) }
        }
    }

    /// Writes `rows` as the tab's text file off the main thread, under a ticket taken now
    /// (a later write or a removal wins). Until it lands, the next host takes them from
    /// ``lastRows``.
    private func writeRows(_ rows: String, to store: TerminalFrameStore, key: TerminalFrameKey) {
        let ticket = store.ticket(for: key)
        lastRows[key] = rows
        Task.detached(priority: .utility) { [weak self] in
            store.save(Data(rows.utf8), for: key, ticket: ticket)
            await self?.rowsWritten(rows, key: key)
        }
    }

    private func rowsWritten(_ rows: String, key: TerminalFrameKey) {
        guard lastRows[key] == rows else { return }
        lastRows[key] = nil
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
        framesBeingWritten[key] = frame
        Task.detached(priority: .utility) { [weak self] in
            if let data = frame.jpegData(compressionQuality: 0.7) { store.save(data, for: key, ticket: ticket) }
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
    /// Per tab with a host: a terminal whose reattach gave up ("Can't reach this terminal") is
    /// reattached on its own with a jittered backoff while the app is in the foreground, instead
    /// of a Reconnect in the page menu whose only answer is yes.
    private var autoRetries: [String: AutoRetry] = [:]
    /// Live mode: a session on the Mac for a terminal tab (a daemon surface),
    /// or nil while there is none yet (the tab then shows "Connecting…").
    var reconnect: (@MainActor (String) -> Void)?
    var sessionProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any TerminalSession)?)?
    /// Live mode: the Mac's screen as text for a tab's grid card (D5).
    var screenTextProvider: (@MainActor (WorkspaceTab, _ macID: String?) async -> String?)?
    /// When each card's screen text is asked for.
    private var screenTextRefresh = TerminalCardScreenRefresh()
    /// Live mode: Files and Links previews from the Mac.
    var artifactSourceProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any ArtifactSource)?)?
    /// Live mode: uploads a terminal attachment to the Mac, returning its path there.
    /// Voice mode's source for a tab's terminal (its agent's Feed events in, typed prompts out).
    var voiceSourceProvider: (@MainActor (WorkspaceTab, Workspace, TerminalModel) -> (any AgentVoiceSource)?)?
    var uploaderProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (@MainActor (LinkUpload.Payload, String) async throws -> String)?)?
    /// Live mode: the tab's upload queue (attachments start sending when picked, cancellable at every stage).
    var attachmentSenderProvider: (@MainActor (WorkspaceTab, _ macID: String) -> (any TerminalAttachmentSending)?)?
    var uploaderDirectoryProvider: (@MainActor (WorkspaceTab, _ macID: String) -> String?)?
    /// DEBUG mock mode (Settings → Developer → Mock): tabs with no live
    /// session run the scripted mock. Ignored outside DEBUG builds.
    var mockDataEnabled = false
    /// The App Review demo account (its terminals open ready for typing).
    var reviewDemo = false
    /// The workspace's Mac, for the connecting placeholder's label.
    var macName: (@MainActor (Workspace) -> String?)?
    /// The link's status line for a Mac (``TerminalModel/linkStatus``): what a page with no saved
    /// copy says past the quiet bound, beside Retry.
    var linkStatus: (@MainActor (_ macID: String) -> String?)?
    /// Opens Connected Devices for a live terminal of a Mac (its session, its Mac).
    var showConnectedDevices: (@MainActor (DaemonTerminalSession, _ macID: String) -> Void)?

    private func host(for tab: WorkspaceTab, in workspace: Workspace, attachLive: Bool = true) -> TerminalTabHost {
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
        // Cards only need the saved frame or the Mac's short `read-screen` reply.
        // Starting a daemon attach for every card makes opening the grid churn
        // sessions, then immediately stop most of them as they leave the warm set.
        // A page still asks for its live session, and `liveDataChanged()` upgrades
        // this placeholder in place when the page becomes live.
        let live = attachLive ? sessionProvider?(tab, workspace.macID) : nil
        if let host = hosts[tab.id], live == nil {
            // A card-only placeholder becomes a page placeholder when the page
            // opens while the Mac is still unavailable. Re-register it so the
            // next live-data publish can attach the page in place.
            if attachLive {
                upgrade.built(tabID: tab.id, workspaceID: workspace.id, live: false, upgradable: true)
                placeholderTabs[tab.id] = (tab, workspace)
            }
            return host
        }
        if live != nil { liveTabs.insert(tab.id) }
        // A placeholder replaced by the live session: its frame carries over,
        // and it stops.
        let previous = hosts[tab.id]
        previous?.model.session.stop()
        // A live tab never builds the mock: without a session it shows the
        // honest connecting placeholder (TerminalSessionChoice).
        let mock = mockDataEnabled && live == nil && sessionProvider == nil
        let session = TerminalSessionChoice.session(live: live, mockDataEnabled: mock, reviewDemo: mock && reviewDemo,
                                                    macName: macName?(workspace), programName: tab.title)
        let artifacts = live == nil ? nil : artifactSourceProvider?(tab, workspace.macID)
        let model = TerminalModel(
            session: session,
            artifactSource: artifacts ?? TerminalSessionChoice.fallbackArtifactSource(mockDataEnabled: mock),
            title: tab.title
        )
        model.hostMacID = workspace.macID
        model.reconnect = { [weak self, weak session] in
            self?.reconnect?(workspace.macID)
            (session?.underlyingSession as? DaemonTerminalSession)?.reconnect()
            self?.liveDataChanged()
        }
        model.setUploader(live == nil ? nil : uploaderProvider?(tab, workspace.macID),
                          directory: live == nil ? nil : uploaderDirectoryProvider?(tab, workspace.macID))
        model.attachmentSender = live == nil ? nil : attachmentSenderProvider?(tab, workspace.macID)
        model.voiceSource = voiceSourceProvider?(tab, workspace, model)
        // The page shown already keeps opening links where it did (R1-0 swaps the host in place).
        model.linkOpener = previous?.model.linkOpener
        // The draft survives the rebuild (a reconnect replaces the host) and the app's restart.
        let draftKey = ComposerDraftStore.key(macID: workspace.macID, tabID: tab.id)
        if let previous { model.adoptComposer(from: previous.model) }
        model.restoreDraft(drafts?.text(for: draftKey))
        model.onDraftChange = { [weak self, weak model] in
            guard let model else { return }
            self?.drafts?.save(model.draftToKeep, for: draftKey)
        }
        // The placeholder's page carries over only through the frame gate: a
        // still of its never-attached surface is a blank page (`TerminalFrameKeep`).
        var frame = key.flatMap { lastFrames.removeValue(forKey: $0) ?? framesBeingWritten[$0] } ?? previous?.model.frameToKeep()
        if frame == nil, let key, let data = frameStore?.load(key) { frame = UIImage(data: data) }
        #if DEBUG
        if frame == nil, live == nil, TerminalColdFrameDemo.servesFrame { frame = TerminalColdFrameDemo.frame() }
        #endif
        model.restoreLastFrame(frame)
        // Its rows, fed to the new surface before the attach: the page is live at once.
        var rows = key.flatMap { lastRows.removeValue(forKey: $0) } ?? previous?.model.rowsToKeep()
        if rows == nil, let key, let data = rowsStore?.load(key) { rows = String(data: data, encoding: .utf8) }
        model.restoreLastRows(rows)
        // How old the saved copy is, for the offline line ("updated 3 min ago").
        if let key {
            model.restoreSavedAt(previous?.model.savedCopyAt)
            for store in [rowsStore, frameStore].compactMap({ $0 }) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: store.url(for: key).path)
                model.restoreSavedAt(attributes?[.modificationDate] as? Date)
            }
        }
        let macID = workspace.macID
        model.linkStatus = { [weak self] in self?.linkStatus?(macID) }
        // The Mac's screen as its `tabs` service last pushed it (on disk across launches): the
        // page takes it as rows if it has none of its own when it arrives, also after the page
        // started (a page opened straight from a list, never as a grid card, never primed).
        primeScreenText(for: tab, in: workspace, model: model)
        if live != nil, let frameStore, let key {
            // The next cold launch shows what was on screen last (R2-5), not
            // the frame from the last time the app went to the background.
            model.frameSaver = {
                let ticket = frameStore.ticket(for: key)
                return { image in
                    if let data = image.jpegData(compressionQuality: 0.7) { frameStore.save(data, for: key, ticket: ticket) }
                }
            }
        }
        model.setAppActive(appActive)
        let host = TerminalTabHost(model: model)
        // A cooled tab's reader goes back to their rows (a live host only: a
        // placeholder never draws them and keeps the place for the live one).
        if live != nil, let place = scrollPlaces.removeValue(forKey: tab.id) { host.restoreScrollPlace(place) }
        hosts[tab.id] = host
        hostFrameKeys[tab.id] = key
        frameLifecycle.hostBuilt(tabID: tab.id)
        upgrade.built(tabID: tab.id, workspaceID: workspace.id, live: live != nil, upgradable: attachLive)
        placeholderTabs[tab.id] = live == nil ? (tab, workspace) : nil
        if let slot = slots[tab.id] { slot.host = host }
        watchReattach(tab.id, model: model)
        workspaceOwner[tab.id] = workspace.id
        hostMacs[tab.id] = workspace.macID
        return host
    }

    /// Drops a tab's host: its Mac attach stops, its frames go.
    private func release(_ id: String) {
        let key = hostFrameKeys.removeValue(forKey: id)
        hosts.removeValue(forKey: id)?.model.session.stop()
        cardViews[id] = nil
        stopWatching(id)
        indicators[id] = nil
        workspaceOwner[id] = nil
        hostMacs[id] = nil
        liveTabs.remove(id)
        warm.remove(id)
        scrollPlaces[id] = nil
        frameLifecycle.release(tabID: id, hostFrameKey: key) { frameKey in
            lastFrames[frameKey] = nil
            framesBeingWritten[frameKey] = nil
            frameStore?.remove(frameKey)
            lastRows[frameKey] = nil
            rowsStore?.remove(frameKey)
        }
        upgrade.removed(tabID: id)
        placeholderTabs[id] = nil
    }

    /// Tabs last shown with an ended shell (``page(for:in:context:)``).
    private var endedShells: Set<String> = []

    /// Drops every host (another account or live data stopped).
    func reset() {
        endedShells = []
        for id in Array(feeds.keys) { stopWatching(id) }
        indicators = [:]
        // Each session releases its size on the Mac before its channel closes.
        for host in hosts.values { host.model.session.stop() }
        hosts = [:]
        slots = [:]
        cardViews = [:]
        heldCardText = [:]
        upgrade.reset()
        placeholderTabs = [:]
        workspaceOwner = [:]
        hostMacs = [:]
        hostFrameKeys = [:]
        frameLifecycle.reset()
        liveTabs = []
        warm = TerminalWarmSet(limit: Self.warmLimit)
        lastFrames = [:]
        lastRows = [:]
        scrollPlaces = [:]
        framesBeingWritten = [:]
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
        host.model.setUploader(uploaderProvider?(tab, workspace.macID),
                               directory: uploaderDirectoryProvider?(tab, workspace.macID))
        for id in warm.touch(tab.id) { cool(id) }
        let slot = slot(for: tab.id, host: host)
        // A web link that opens on the Mac opens beside the terminal, in this workspace (the Mac's
        // Cmd-click); a public page opens on this iPhone (TerminalLinkRoute).
        host.model.linkOpener = context.openLink
        return AnyView(TerminalTabSlotPage(slot: slot, insets: context.safeAreaInsets, chromeTop: context.chromeTop,
                                           isInteractive: context.isInteractive, isOnPage: context.isOnPage))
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
        if let key, let rows = host.model.rowsToKeep() {
            if let rowsStore { writeRows(rows, to: rowsStore, key: key) } else { lastRows[key] = rows }
        }
        var frameState = "none"
        if let key, let frame = host.model.frameToKeep() {
            if let frameStore, host.model.drewLiveOutput {
                writeFrame(frame, to: frameStore, key: key)
                frameState = "on disk"
            } else if let frameStore, FileManager.default.fileExists(atPath: frameStore.url(for: key).path) {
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
        liveTabs.remove(id)
        warmLog.info("terminal tab \(id, privacy: .public) cooled (warm set of \(Self.warmLimit, privacy: .public)), last frame \(frameState, privacy: .public), reader \(placeState, privacy: .public)")
    }

    // MARK: Reattach indicator (design/terminal P5)

    /// The tab's indicator, made on first read and kept, so the tab list
    /// that read it observes it before the tab's host exists. Not observed
    /// state itself: making one during a view update notifies nothing.
    private func indicator(_ id: String) -> ReattachIndicator<ContinuousClock> {
        if let indicator = indicators[id] { return indicator }
        // The pill says "Reattaching…" only once an outage lasted as long as the
        // composer's quiet line waits (10 s): a blip changes nothing on screen.
        let indicator = ReattachIndicator(clock: ContinuousClock(), delay: QuietStatusGate.threshold)
        indicators[id] = indicator
        return indicator
    }

    /// Feeds the tab's indicator from its host model's connection state.
    private func watchReattach(_ id: String, model: TerminalModel) {
        stopWatching(id)
        let indicator = indicator(id)
        let retry = AutoRetry()
        retry.update(foreground: appActive)
        retry.setAttempt { [weak model] in await Self.reattach(model) }
        autoRetries[id] = retry
        feeds[id] = Task { [weak indicator, weak retry, model] in
            for await state in Observations({ model.connectionState }) {
                // Failing from a gave-up reattach until it attaches; a Mac gone offline is the
                // link's to bring back (it reattaches every session), and a reattach under way
                // (connecting, reattaching) changes nothing, so the backoff keeps its place.
                switch state {
                case .failed: retry?.update(failing: true)
                case .attached, .offline: retry?.update(failing: false)
                case .connecting, .reattaching: break
                }
                guard let indicator else { return }
                if case .offline = state { indicator.update(offline: true) } else { indicator.update(offline: false) }
                // Any outage (a reattach, a first connect, a failure, an offline
                // Mac) says so in the pill past the quiet bound: the page has no
                // status row, and a blip draws nothing.
                indicator.update(reattaching: !state.isAttached)
            }
        }
    }

    /// The host went away (closed or cooled). A cooled tab's next host feeds
    /// the same indicator again.
    private func stopWatching(_ id: String) {
        feeds.removeValue(forKey: id)?.cancel()
        autoRetries.removeValue(forKey: id)?.update(visible: false)
        indicators[id]?.cancel()
    }

    /// One automatic reattach of a terminal that gave up: the Mac's link and the attach again
    /// (`TerminalModel.reconnect`), returning once it answered (attached, or failed again after
    /// the session's own reattach backoff), at most a minute on.
    private static func reattach(_ model: TerminalModel?) async {
        guard let model, let reconnect = model.reconnect else { return }
        await reconnect()
        // The session leaves `.failed` as the reattach starts; a reattach that did not start
        // (no handler, ended) answers at once.
        let started = await ObservationWait({ [weak model] in
            guard let state = model?.connectionState else { return true }
            if case .failed = state { return false }
            return true
        }, budget: .seconds(2)).value
        guard started else { return }
        _ = await ObservationWait({ [weak model] in
            guard let state = model?.connectionState else { return true }
            if case .failed = state { return true }
            return state.isAttached
        }, budget: .seconds(60)).value
    }

    /// A read (no host is created): the tab's pill says "Can't connect" or
    /// "Mac offline" only once its outage has
    /// lasted `QuietStatusGate.threshold`; before that the tab shows its last
    /// frame and says nothing. The only place a terminal tab shows its
    /// connection: no row by the composer (Leo, 2026-11-17: "The reconnect
    /// takes an extra line").
    func statusSubtitle(for tab: WorkspaceTab) -> String? {
        let indicator = indicator(tab.id)
        guard indicator.isShown else { return nil }
        let model = hosts[tab.id]?.model
        // With the saved copy's age: "Mac offline · updated 3 min ago" (Leo, 2026-11-25).
        if indicator.isOffline { return model?.offlineSubtitle(String(localized: "Mac offline")) ?? String(localized: "Mac offline") }
        // Still reattaching (or no host yet): nothing, the pill keeps its usual words (Leo, 2026-11-24).
        return model.flatMap { $0.offlineSubtitle($0.connectionState.pillSubtitle) }
    }

    func focusInput(for tab: WorkspaceTab, in workspace: Workspace) {
        host(for: tab, in: workspace).model.focusComposer()
    }

    func draft(_ text: String, for tab: WorkspaceTab, in workspace: Workspace) {
        let model = host(for: tab, in: workspace).model
        model.composerText = text
        model.focusComposer()
    }

    func sendPrompt(_ text: String, for tab: WorkspaceTab, in workspace: Workspace) -> Bool {
        host(for: tab, in: workspace).model.sendPrompt(text)
    }

    func interruptAgent(for tab: WorkspaceTab, in workspace: Workspace) -> Bool {
        host(for: tab, in: workspace).model.interruptAgent()
    }

    /// Each tab's card view, made once per slot: a card body is a lookup.
    private var cardViews: [String: (slot: ObjectIdentifier, view: AnyView)] = [:]

    func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView {
        if let slot = slots[tab.id], let cached = cardViews[tab.id], cached.slot == ObjectIdentifier(slot),
           hostMacs[tab.id] == workspace.macID { return cached.view }
        // A card shown before its tab was prepared (or after its slot was
        // cooled): its host and slot are made now, once.
        let host = host(for: tab, in: workspace, attachLive: false)
        primeScreenText(for: tab, in: workspace, model: host.model)
        let slot = slot(for: tab.id, host: host)
        // A new host (first card, or after a cool or a Mac swap) asks for the
        // Mac's screen after this update, as `prepareCard` does.
        Task { @MainActor [weak self, weak model = host.model] in
            guard let self, let model else { return }
            self.refreshScreenText(for: tab, model: model)
        }
        return cardView(tab.id, slot: slot)
    }

    /// The screen the Mac pushed of a tab not opened in this launch (its `tabs` service, kept
    /// on disk across launches): the card draws it at once, with no round trip, or as soon as the
    /// disk read brings it (a cold launch builds the cards before that read is done). The read
    /// below replaces it with the Mac's screen now.
    private func primeScreenText(for tab: WorkspaceTab, in workspace: Workspace, model: TerminalModel) {
        // A started page that has nothing of its own yet takes it too (``TerminalModel/takesLateSeed``):
        // the disk read often lands after the page's first layout, and the page then showed a
        // placeholder over a blank surface for the whole outage (Leo, 2026-11-25, Kumquat).
        guard model.cardScreenText == nil, !model.pageStarted || model.takesLateSeed,
              let key = snapshots.key(macID: workspace.macID, tabID: tab.id) else { return }
        MacTabCards.shared.whenScreen(key) { [weak model] screen in
            guard let model, model.cardScreenText == nil, !model.pageStarted || model.takesLateSeed else { return }
            model.cardScreenText = screen
        }
    }

    func prepareCard(for tab: WorkspaceTab, in workspace: Workspace) {
        let host = host(for: tab, in: workspace, attachLive: false)
        primeScreenText(for: tab, in: workspace, model: host.model)
        _ = cardView(tab.id, slot: slot(for: tab.id, host: host))
        refreshScreenText(for: tab, model: host.model)
    }

    private func cardView(_ id: String, slot: TerminalTabSlot) -> AnyView {
        if let cached = cardViews[id], cached.slot == ObjectIdentifier(slot) { return cached.view }
        let view = AnyView(TerminalTabSlotCard(slot: slot, tabID: id, snapshots: snapshots,
                                               insets: EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)))
        cardViews[id] = (ObjectIdentifier(slot), view)
        return view
    }

    /// A tab not opened in this launch shows the Mac's screen in its card
    /// (D5): asked for when the card is built (at most every 3 s per tab),
    /// whenever the grid opens, and again after a read that brought nothing
    /// (`TerminalCardScreenRefresh`). Until it arrives the card's saved frame
    /// is drawn as not current (T-TABS-01).
    /// `live`: the grid's own refresh (D6), which also asks for a started
    /// tab whose page is off screen, at the grid's shorter interval.
    private func refreshScreenText(for tab: WorkspaceTab, model: TerminalModel, gridOpening: Bool = false, live: Bool = false) {
        guard let provider = screenTextProvider, live || !model.pageStarted else { return }
        guard let request = screenTextRefresh.begin(tab.id, now: Date(), gridOpening: gridOpening,
                                                    interval: live ? TerminalCardLiveRefresh.screenTextInterval : TerminalCardScreenRefresh.interval)
        else {
            // One is still out: output after it began waits for the next read.
            if live { liveRefresh.readAgain(tab.id, now: CACurrentMediaTime()) }
            return
        }
        liveRefresh.reading(tab.id)
        let macID = hostMacs[tab.id]
        Task { @MainActor [weak self, weak model] in
            let text = await provider(tab, macID)
            guard let self else { return }
            guard let text else {
                self.screenTextRefresh.failed(tab.id, request: request)
                if live {
                    self.liveRefresh.readAgain(tab.id, now: CACurrentMediaTime())
                    self.wakeLiveRefresh()
                }
                return
            }
            // A slower older reply never replaces a newer card text (A6).
            guard self.screenTextRefresh.finished(tab.id, request: request) else { return }
            guard let model, live || !model.pageStarted else { return }
            // The grid is scrolling: the card keeps what it shows, and the text
            // lands once the grid stops (`overviewScrollingChanged`).
            if self.liveRefresh.isScrolling {
                self.heldCardText[tab.id] = (model, text, live)
                return
            }
            // Unchanged text is only re-dated (still the Mac's screen now), so
            // an unchanged card is not redrawn every second (r13 review).
            if model.cardScreenText != text { model.cardScreenText = text } else if live { model.confirmCardScreenText() }
        }
    }

    func overviewWillAppear(active tab: WorkspaceTab) {
        hosts[tab.id]?.prepareCard()
    }

    func overviewWillAppear(inactive tabs: [WorkspaceTab]) {
        // A tab whose card was never built has no host yet: its card asks
        // when the grid builds it.
        for tab in tabs { if let model = hosts[tab.id]?.model { refreshScreenText(for: tab, model: model, gridOpening: true) } }
    }

    // MARK: Cards while the grid shows (full verify D6, T-TABS-01)

    private var liveRefresh = TerminalCardLiveRefresh()
    private var liveRefreshTask: Task<Void, Never>?
    /// The workspace's terminal tabs as they are now, while the grid shows.
    private var gridTabs: (@MainActor () -> [WorkspaceTab])?
    /// Sources told of the Mac's terminal output (`observeOutput`).
    private var outputObservers: [(owner: Weak, handler: @MainActor (String?, String) -> Void)] = []
    private struct Weak { weak var object: AnyObject? }

    func overviewVisibilityChanged(_ visible: Bool, tabs: @escaping @MainActor () -> [WorkspaceTab]) {
        liveRefresh.setVisible(visible, now: CACurrentMediaTime())
        liveRefreshTask?.cancel()
        liveRefreshTask = nil
        gridTabs = visible ? tabs : nil
        // A grid that hid mid-scroll never reports its stop: nothing shows the
        // cards now, so what was held lands here instead of staying held.
        if !visible {
            liveRefresh.setScrolling(false, now: CACurrentMediaTime())
            applyHeldCardText()
        }
        wakeLiveRefresh()
    }

    func overviewScrollingChanged(_ scrolling: Bool) {
        liveRefresh.setScrolling(scrolling, now: CACurrentMediaTime())
        if !scrolling { applyHeldCardText() }
        wakeLiveRefresh()
    }

    /// Screen reads that came back while the grid scrolled, newest per tab
    /// (Leo, 2026-11-22: "new updates even are a maybe").
    private var heldCardText: [String: (model: TerminalModel, text: String, live: Bool)] = [:]

    private func applyHeldCardText() {
        guard !heldCardText.isEmpty else { return }
        let held = heldCardText
        heldCardText = [:]
        for (id, entry) in held where hosts[id]?.model === entry.model {
            // The same rule as a read that lands at rest: the grid's own refresh
            // also fills a started tab's card, and only it re-dates unchanged text.
            guard entry.live || !entry.model.pageStarted else { continue }
            if entry.model.cardScreenText != entry.text { entry.model.cardScreenText = entry.text } else if entry.live { entry.model.confirmCardScreenText() }
        }
    }

    func sceneActiveChanged(_ active: Bool) {
        liveRefresh.setAppActive(active, now: CACurrentMediaTime())
        if !active {
            liveRefreshTask?.cancel()
            liveRefreshTask = nil
        }
        wakeLiveRefresh()
    }

    func captureCard(for tab: WorkspaceTab, fresh: Bool, onlyIfChanged: Bool, keep: @escaping @MainActor (UIImage) -> Void) {
        guard let model = hosts[tab.id]?.model else { return }
        // Copied in this call while the page is in a window, composed off the main thread
        // (`captureSnapshotOffMain`, as the grid's opening does): never rendered in the tap.
        // `onlyIfChanged` (going to the background): a page that drew nothing since its card was
        // taken keeps that card, so `keep` hears the same picture and nothing is encoded again.
        let changed = model.snapshot == nil || model.cardIsBehind
        if fresh, model.canCaptureCard, !onlyIfChanged || changed { model.captureSnapshotOffMain() }
        Task { @MainActor [weak model] in
            guard let model, let image = await model.cardPictureToKeep() else { return }
            keep(image)
        }
    }

    func hostsCard(for tab: WorkspaceTab) -> Bool {
        hosts[tab.id] != nil
    }

    func useCardPictures(_ snapshots: TabCardSnapshots) {
        guard snapshots !== self.snapshots else { return }
        self.snapshots = snapshots
        // Cards built for the other store are built again for this one.
        cardViews = [:]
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
            // A page whose output stream stopped (off screen past its grace) shows its cache:
            // its card reads the Mac's screen instead of copying the page.
            return TerminalCardLiveRefresh.Tab(id: tab.id, pageStarted: model.pageStarted,
                                               capturable: model.pageStarted && model.canCaptureCard && model.outputStreaming,
                                               behind: model.cardIsBehind)
        }
        for action in liveRefresh.due(states, now: CACurrentMediaTime()) {
            switch action {
            case .snapshot(let id):
                hosts[id]?.model.refreshCardSnapshot()
            case .screenText(let id):
                guard let tab = known.first(where: { $0.id == id }), let model = hosts[id]?.model else { continue }
                // A live tab not attached yet shows its connecting card.
                if model.pageStarted, !model.connectionState.isAttached {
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

    func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction] {
        let model = host(for: tab, in: workspace).model
        // The keyboard toggle and ^C live on the key bar, and Back leaves
        // the workspace, so the menu does not repeat them (design/terminal P1).
        var actions: [TerminalTabAction] = []
        // No Reconnect: a terminal whose reattach gave up is reattached on its own
        // (`autoRetries`), and the pill says the state past the quiet bound.
        // A Mac terminal: who shows it, the size each asks for, and the Mac's sizing policy.
        if let live = model.session.underlyingSession as? DaemonTerminalSession, let macID = hostMacs[tab.id], let show = showConnectedDevices {
            actions.append(TerminalTabAction(title: "Connected Devices…", systemImage: "laptopcomputer.and.iphone") { show(live, macID) })
        }
        // Fit to Phone, also directly in the title capsule (Leo, 2026-11-21): on,
        // the Mac's terminal resizes to the phone; off, the phone projects it.
        if liveTabs.contains(tab.id) {
            actions.append(fitToPhoneAction(model: model, tab: tab, in: workspace))
            // The projection's exception undone by hand: typing into a TUI fitted it to the
            // phone on its own (`TerminalProjectingSession`); this gives the Mac its size back
            // and forgets the program.
            if model.session.fitsToPhone == true {
                actions.append(TerminalTabAction(title: "Keep the Mac's Size", systemImage: "macbook") {
                    model.session.toggleFitToPhone()
                })
            }
        }
        return actions + [
            TerminalTabAction(title: "Files and Links", systemImage: "folder") { model.showFilesAndLinks() },
            TerminalTabAction(title: "Paste", systemImage: "doc.on.clipboard") { model.paste() },
            TerminalTabAction(title: "Find…", systemImage: "magnifyingglass") { model.showFind() },
            // Wide output on its own page (Leo, 2026-11-23): Wide on, the key row and composer away.
            TerminalTabAction(title: "Wide View", systemImage: "arrow.left.and.right.square") { model.openWideView() },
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
            // Connecting or reattaching, the text is queued for the attach (`sendText`'s own
            // rule): the menu never blocks input Leo can type (2026-11-24, "grayed out and I
            // can't interact with anything at all").
            TerminalTabAction(title: "Send Text…", systemImage: "text.cursor",
                              isEnabled: model.connectionState.composerNotSentNotice == nil) {
                model.showSendText()
            },
            TerminalTabAction(title: "Scroll to Top", systemImage: "arrow.up.to.line", isEnabled: !model.isTUI) { model.scrollToTop() },
            TerminalTabAction(title: "Scroll to Bottom", systemImage: "arrow.down.to.line", isEnabled: model.isScrolledUp) { model.scrollToBottom() },
        ]
    }

    func titleAction(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalTabAction? {
        // prepareCard creates the slot before TabsKit reads the toolbar. Reading its
        // observed host updates this button after a reconnect or a mode change.
        guard let model = slots[tab.id]?.host.model, liveTabs.contains(tab.id),
              hostMacs[tab.id] == workspace.macID else { return nil }
        return fitToPhoneAction(model: model, tab: tab, in: workspace)
    }

    private func fitToPhoneAction(model: TerminalModel, tab: WorkspaceTab, in workspace: Workspace) -> TerminalTabAction {
        // The program's remembered choice, which `TerminalSessionChoice` builds from:
        // with Re-wrap on Phone off (the default, #62286) a page that keeps the Mac's
        // grid is a plain session too, so the session's type can't say "not fit".
        let fits = fitToPhoneMemory.fitToPhone(for: model.session.programName)
        return TerminalTabAction(title: TerminalFitToPhoneMemory.title, systemImage: fits ? "checkmark" : "iphone",
                                 isSelected: fits) { [weak self] in
            // Read the current session at the tap, even if an open menu predates a
            // reconnect or the foreground program changed while it was open.
            guard let self, let current = self.hosts[tab.id]?.model else { return }
            let program = current.session.programName
            self.setFitToPhone(!self.fitToPhoneMemory.fitToPhone(for: program), program: program,
                              tab: tab, in: workspace)
        }
    }

    /// Per-program Fit to Phone (the title button and page menu's shared toggle).
    var fitToPhoneMemory = TerminalFitToPhoneMemory()

    /// Remembers `program`'s Fit to Phone and applies it now: this tab's host is built
    /// again on a new session (projected or not, `TerminalSessionChoice`) and swapped
    /// into the page in place, as a placeholder is for the live session (its frame, draft
    /// and the reader's place carry over). Other warm tabs of the program cool, so each
    /// builds in the new mode when it is shown next.
    private func setFitToPhone(_ fit: Bool, program: String, tab: WorkspaceTab, in workspace: Workspace) {
        fitToPhoneMemory.set(fit, for: program)
        for (id, other) in hosts where id != tab.id && other.model.session.programName == program
            && (other.model.session is TerminalProjectingSession) == fit {
            cool(id)
        }
        guard let old = hosts[tab.id], liveTabs.contains(tab.id) else { return }
        if let place = old.scrollPlace() { scrollPlaces[tab.id] = place }
        // Not live for `host(for:in:)`, which then asks for a new session instead of
        // returning this host.
        liveTabs.remove(tab.id)
        if host(for: tab, in: workspace) === old {
            // No live session now: the tab keeps its host (the next build follows the choice).
            liveTabs.insert(tab.id)
            scrollPlaces[tab.id] = nil
        }
    }

    /// The open terminal tab's model: voice mode reads it in every build, and DEBUG demos
    /// drive the tab through it.
    func model(forTabID id: String) -> TerminalModel? { hosts[id]?.model }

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
    var chromeTop: CGFloat?
    let isInteractive: Bool
    let isOnPage: Bool

    var body: some View {
        TerminalTabPage(host: slot.host, insets: insets, chromeTop: chromeTop, isInteractive: isInteractive,
                        isOnPage: isOnPage)
            .id(ObjectIdentifier(slot.host))
    }
}

struct TerminalTabSlotCard: View {
    let slot: TerminalTabSlot
    /// For the UI tests' face probe (`TabCardFaceRecord`).
    let tabID: String
    /// Where its last-known picture is read: the store the tabs source keeps pictures in
    /// (`GhosttyTerminalTabContent.useCardPictures`), so a capture on leaving the tab is the
    /// picture this card reads.
    let snapshots: TabCardSnapshots
    let insets: EdgeInsets

    /// The tab's last-known picture in `snapshots`, keyed as the grid keys it (the account, the
    /// tab's Mac and the tab's id), asked of the disk again if the cache let it go.
    static func lastKnown(in snapshots: TabCardSnapshots, macID: String?, tabID: String) -> UIImage? {
        guard let macID, let key = snapshots.key(macID: macID, tabID: tabID) else { return nil }
        let entry = snapshots.entry(key)
        if entry.image == nil { snapshots.warm([key]) }
        return entry.image
    }

    var body: some View {
        // The tab's last-known picture (its Mac's thumbnail, or one this phone drew) stands in for the
        // labeled placeholder, and is asked of the disk again if the cache let it go.
        let known = Self.lastKnown(in: snapshots, macID: slot.host.model.hostMacID, tabID: tabID)
        let card = TerminalTabCard(model: slot.host.model, insets: insets, fallback: known)
        let content = card.content
        card
            .id(ObjectIdentifier(slot.host))
            .modifier(TabCardFaceRecord(tabID: tabID, face: content == .nothing && known != nil ? "lastKnown" : "\(content)"))
    }
}
#endif
