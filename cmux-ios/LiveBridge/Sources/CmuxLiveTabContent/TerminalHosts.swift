import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "terminal")

/// The terminals behind a workspace's terminal tabs: one host (the terminal's model and its
/// renderer) per tab, made when the tab is first shown and kept while the tab is open.
///
/// The `warmLimit` most recently shown tabs keep their renderer and parsed screen, so switching
/// between them needs no new one. An older tab is cooled: its session detaches, its renderer
/// goes, and its last frame stays, which its page shows at once while it attaches again.
///
/// A tab whose Mac does not list it yet gets a stand-in; it moves to its Mac's session, in the
/// page already on screen, as soon as there is one (`offerSessions`).
@MainActor
final class TerminalHosts {
    /// Renderers (parsed screens) kept across tab switches.
    static let warmLimit = 4

    let frames = TerminalFrames()
    let reattach = TerminalReattachLine()
    private let source: any TerminalSource
    /// Each tab's composer draft, kept across rebuilds and launches. Nil: not kept.
    private let drafts: ComposerDraftStore?

    private var hosts: [String: TerminalTabHost] = [:]
    private var slots: [String: TerminalSlot] = [:]
    private var warm = TerminalWarmSet<String>(limit: TerminalHosts.warmLimit)
    /// Tabs whose host runs on its Mac's session (the rest are stand-ins or scripted).
    private var liveTabs: Set<String> = []
    /// Each host's workspace and Mac. Tab ids repeat across Macs: a tab of another Mac with the
    /// same id gets its own host, never this one.
    private var workspaces: [String: String] = [:]
    private var macs: [String: String] = [:]
    /// Tabs on a stand-in and where they live, offered their Mac's session when it may exist.
    private var upgrade = TerminalTabUpgrade()
    private var standIns: [String: (tab: WorkspaceTab, workspace: Workspace)] = [:]
    private var upgradeWatch: Task<Void, Never>?
    /// Tabs a workspace no longer lists: let go once they stay missing on a connected Mac.
    private var missing = MissingGrace<String>()
    /// Cooled tabs' places in their scrollback, handed to the tab's next host so its replay puts
    /// the reader back. A tab that followed the prompt has none.
    private var scrollPlaces: [String: TerminalScrollPlace] = [:]
    /// Tabs last shown with an ended shell.
    private var endedShells: Set<String> = []
    /// Tabs whose page was asked for (a host only ever shown as a card has no renderer).
    private var paged: Set<String> = []
    /// The account the hosts were built for.
    private var accountID: String?
    private var appActive = true

    init(source: any TerminalSource, drafts: ComposerDraftStore?) {
        self.source = source
        self.drafts = drafts
    }

    // MARK: Reading

    /// The tab's terminal, if it has one. Makes nothing.
    func model(_ tabID: String) -> TerminalModel? { hosts[tabID]?.model }
    func host(_ tabID: String) -> TerminalTabHost? { hosts[tabID] }
    func macID(_ tabID: String) -> String? { macs[tabID] }
    func isLive(_ tabID: String) -> Bool { liveTabs.contains(tabID) }
    /// Whether the tab's page was asked for since its host was made.
    func hasPage(_ tabID: String) -> Bool { paged.contains(tabID) }
    /// The tabs that have a terminal on `macID`.
    func tabs(onMac macID: String) -> [String] { macs.filter { $0.value == macID && hosts[$0.key] != nil }.map(\.key) }
    /// The tabs running on their Mac's session.
    var liveModels: [(tabID: String, model: TerminalModel)] {
        hosts.compactMap { liveTabs.contains($0.key) ? ($0.key, $0.value.model) : nil }
    }

    // MARK: Pages and cards

    /// The slot of a tab's page, on its Mac's session when there is one. Makes the tab the most
    /// recently shown, and cools the tabs that fall out of the warm set.
    func pageSlot(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalSlot {
        // Restart Shell keeps the tab id: its attach to the dead shell ended for good, so a tab
        // that is live again gets a fresh host (and a fresh attach).
        if source.shellEnded(tab, in: workspace) {
            endedShells.insert(tab.id)
        } else if endedShells.remove(tab.id) != nil {
            cool(tab.id)
            // A new shell: the old one's scrollback is not its own.
            scrollPlaces[tab.id] = nil
        }
        let host = host(for: tab, in: workspace)
        let ref = source.ref(tab, in: workspace)
        host.model.setUploader(source.uploader(ref), directory: source.uploadDirectory(ref))
        for id in warm.touch(tab.id) { cool(id) }
        paged.insert(tab.id)
        return slot(tab.id, host: host)
    }

    /// The slot of a tab's card. A card needs only a kept frame or the Mac's screen as text, so
    /// its host starts no session; the page asks for one when it opens.
    func cardSlot(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalSlot {
        if let slot = slots[tab.id], macs[tab.id] == source.ref(tab, in: workspace).macID { return slot }
        return slot(tab.id, host: host(for: tab, in: workspace, attachLive: false))
    }

    /// The slot a tab already has, if any. Makes nothing.
    func existingSlot(_ tabID: String) -> TerminalSlot? { slots[tabID] }

    private func slot(_ tabID: String, host: TerminalTabHost) -> TerminalSlot {
        if let slot = slots[tabID] {
            if slot.host !== host { slot.host = host }
            return slot
        }
        let slot = TerminalSlot(host: host)
        slots[tabID] = slot
        return slot
    }

    // MARK: Hosts

    /// The tab's host: the one it has, or a new one. `attachLive`: ask the Mac for the tab's
    /// session (a page does; a card does not).
    func host(for tab: WorkspaceTab, in workspace: Workspace, attachLive: Bool = true) -> TerminalTabHost {
        let id = tab.id
        // Another account signed in: nothing of the last one's terminals stays.
        if accountID != source.accountID {
            if !hosts.isEmpty { reset() }
            accountID = source.accountID
        }
        let ref = source.ref(tab, in: workspace)
        // Another Mac's tab with the same id: its host (and its attach) goes, and this tab builds
        // its own on its own Mac.
        if hosts[id] != nil, let owner = macs[id], owner != ref.macID {
            log.info("terminal tab \(id, privacy: .public) now shows another Mac's tab: new host")
            release(id)
        }
        // A stand-in built before the Mac listed the tab is replaced once the tab has a session.
        if let host = hosts[id], liveTabs.contains(id) || !source.servesMacs { return host }
        let live = attachLive ? source.session(ref, title: tab.title) : nil
        if let host = hosts[id], live == nil {
            // A card's stand-in becomes a page's when the page opens while the Mac is still
            // away: from now on it is offered the Mac's session.
            if attachLive {
                upgrade.built(tabID: id, workspaceID: workspace.id, live: false, upgradable: true)
                standIns[id] = (tab, workspace)
                watchUpgrades()
            }
            return host
        }
        if live != nil { liveTabs.insert(id) }
        // A stand-in replaced by the Mac's session: its frame carries over, and it stops.
        let previous = hosts[id]
        previous?.model.session.stop()
        // A tab of a Mac never runs the scripted shell: without a session it says it is connecting.
        let demo = live == nil && !source.servesMacs ? source.demo : nil
        let session = TerminalSessionChoice.session(
            live: live, mockDataEnabled: demo != nil, reviewDemo: demo == .settled,
            macName: workspace.macName, programName: tab.title
        )
        let artifacts = live == nil ? nil : source.artifactSource(ref)
        let model = TerminalModel(
            session: session,
            artifactSource: artifacts ?? TerminalSessionChoice.fallbackArtifactSource(mockDataEnabled: demo != nil),
            title: tab.title
        )
        model.hostMacID = ref.macID
        model.reconnect = { [weak self, weak session] in
            self?.source.reconnect(macID: ref.macID)
            (session?.underlyingSession as? DaemonTerminalSession)?.reconnect()
            self?.offerSessions()
        }
        model.setUploader(live == nil ? nil : source.uploader(ref), directory: live == nil ? nil : source.uploadDirectory(ref))
        model.attachmentSender = live == nil ? nil : source.attachmentSender(ref)
        // The page shown already keeps opening links where it did.
        model.linkOpener = previous?.model.linkOpener
        // The draft survives the rebuild (a reconnect replaces the host) and the app's restart.
        let draftKey = ComposerDraftStore.key(macID: ref.macID, tabID: id)
        if let previous { model.adoptComposer(from: previous.model) }
        model.restoreDraft(drafts?.text(for: draftKey))
        model.onDraftChange = { [weak self, weak model] in
            guard let model else { return }
            self?.drafts?.save(model.draftToKeep, for: draftKey)
        }
        let key = frames.key(ref, accountID: source.accountID)
        model.restoreLastFrame(frames.frame(for: key, replacing: previous?.model))
        frames.hostBuilt(tabID: id, key: key, model: model, isLive: live != nil)
        model.setAppActive(appActive)
        let host = TerminalTabHost(model: model)
        // A cooled tab's reader goes back to their rows (a live host only: a stand-in never draws
        // them and keeps the place for the live one).
        if live != nil, let place = scrollPlaces.removeValue(forKey: id) { host.restoreScrollPlace(place) }
        hosts[id] = host
        upgrade.built(tabID: id, workspaceID: workspace.id, live: live != nil, upgradable: attachLive)
        standIns[id] = live == nil ? (tab, workspace) : nil
        if let slot = slots[id] { slot.host = host }
        reattach.watch(id, model: model)
        workspaces[id] = workspace.id
        macs[id] = ref.macID
        watchUpgrades()
        return host
    }

    /// Tabs still on a stand-in get their Mac's session now, in the page already shown.
    func offerSessions() {
        guard source.servesMacs else { return }
        let ready = upgrade.upgradable { [standIns, source] id in
            standIns[id].map { source.hasSession(source.ref($0.tab, in: $0.workspace)) } ?? false
        }
        for id in ready {
            guard let place = standIns[id] else { continue }
            let host = host(for: place.tab, in: place.workspace)
            if liveTabs.contains(id) {
                _ = slot(id, host: host)
                log.info("terminal tab \(id, privacy: .public) moved from the stand-in to its live session")
            }
        }
    }

    /// Follows what the stand-ins wait for, for as long as there is one: each time a Mac lists
    /// its tabs again, they are offered their sessions.
    private func watchUpgrades() {
        guard !upgrade.placeholders.isEmpty, source.servesMacs else {
            upgradeWatch?.cancel()
            upgradeWatch = nil
            return
        }
        guard upgradeWatch == nil else { return }
        upgradeWatch = Task { [weak self, source] in
            for await _ in Observations({ source.sessionsRevision }) {
                guard let self, !Task.isCancelled else { return }
                self.offerSessions()
                if self.upgrade.placeholders.isEmpty {
                    self.upgradeWatch = nil
                    return
                }
            }
        }
    }

    // MARK: Letting go

    /// The workspace lists `open` now: hosts of its tabs that stay missing on a connected Mac go.
    /// A tab missing from one listing (a reconnect lists in pieces) keeps its host: its place in
    /// the scrollback, its focus and its sheets.
    func settle(workspace: Workspace, open: Set<String>) {
        let mine = workspaces.filter { $0.value == workspace.id }.map(\.key)
        for id in missing.expired(held: mine, present: open, linkUp: source.isLinkUp(macID: workspace.macID)) { close(id) }
    }

    /// The tab closed: its host, its Mac attach, its frames and its slot go.
    func close(_ id: String) {
        release(id)
        slots[id] = nil
        reattach.forget(id)
        endedShells.remove(id)
    }

    /// Drops a tab's host: its Mac attach stops, its frames go.
    private func release(_ id: String) {
        hosts.removeValue(forKey: id)?.model.session.stop()
        reattach.stop(id)
        workspaces[id] = nil
        macs[id] = nil
        liveTabs.remove(id)
        warm.remove(id)
        paged.remove(id)
        scrollPlaces[id] = nil
        frames.released(tabID: id)
        upgrade.removed(tabID: id)
        standIns[id] = nil
    }

    /// Releases a tab that fell out of the warm set: its Mac attach and its renderer go, its last
    /// frame stays for the card and for the page when it is shown again.
    private func cool(_ id: String) {
        guard let host = hosts.removeValue(forKey: id) else { return }
        // The page as it is now (not only a card's snapshot, which a tab never shown in the grid
        // lacks): its next host shows it at once while it attaches.
        let frameState = frames.cooled(tabID: id, model: host.model)
        // Where the reader was, for the next host (nil: following the prompt, or a full-screen
        // app). A live host only: a stand-in's page drew nothing of the Mac's.
        var placeState = "follows"
        if liveTabs.contains(id) {
            scrollPlaces[id] = host.scrollPlace()
            if let place = scrollPlaces[id] { placeState = "\(place.rowsFromEnd) rows from the end" }
        }
        slots[id] = nil
        paged.remove(id)
        upgrade.removed(tabID: id)
        standIns[id] = nil
        host.model.session.stop()
        reattach.stop(id)
        liveTabs.remove(id)
        log.info("terminal tab \(id, privacy: .public) cooled (warm set of \(Self.warmLimit, privacy: .public)), last frame \(frameState, privacy: .public), reader \(placeState, privacy: .public)")
    }

    /// Drops every host (another account).
    func reset() {
        endedShells = []
        reattach.reset()
        // Each session releases its size on the Mac before its channel closes.
        for host in hosts.values { host.model.session.stop() }
        hosts = [:]
        slots = [:]
        upgrade.reset()
        standIns = [:]
        upgradeWatch?.cancel()
        upgradeWatch = nil
        workspaces = [:]
        macs = [:]
        liveTabs = []
        paged = []
        warm = TerminalWarmSet(limit: Self.warmLimit)
        scrollPlaces = [:]
        frames.reset()
    }

    // MARK: The app in front

    func setAppActive(_ active: Bool) {
        appActive = active
        for host in hosts.values { host.model.setAppActive(active) }
        if !active { frames.save(liveModels) }
    }

    // MARK: Fit to Phone

    /// Per-program Fit to Phone (the page menu's toggle).
    private var fitMemory = TerminalFitToPhoneMemory()

    /// Whether `program`'s terminals resize the Mac's terminal to the phone.
    func fitsToPhone(_ program: String) -> Bool { fitMemory.fitToPhone(for: program) }

    /// Remembers `program`'s Fit to Phone and applies it now: this tab's host is built again on a
    /// new session and swapped into the page in place (its frame, draft and the reader's place
    /// carry over). Other warm tabs of the program cool, so each builds in the new mode when it
    /// is shown next.
    func setFitToPhone(_ fit: Bool, program: String, tab: WorkspaceTab, in workspace: Workspace) {
        fitMemory.set(fit, for: program)
        for (id, other) in hosts where id != tab.id && other.model.session.programName == program
            && (other.model.session is TerminalProjectingSession) == fit {
            cool(id)
        }
        guard let old = hosts[tab.id], liveTabs.contains(tab.id) else { return }
        if let place = old.scrollPlace() { scrollPlaces[tab.id] = place }
        // Not live for `host(for:in:)`, which then asks for a new session instead of returning
        // this host.
        liveTabs.remove(tab.id)
        if host(for: tab, in: workspace) === old {
            // No session now: the tab keeps its host (the next build follows the choice).
            liveTabs.insert(tab.id)
            scrollPlaces[tab.id] = nil
        }
    }
}
