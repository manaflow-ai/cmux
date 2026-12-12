import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextTabs

extension AgentPageHibernation {
    /// The App's side of ``CEFChatRendererRecycle``: after each renderer check (`CEFPageRendererGC`), a chat renderer
    /// past its bound whose pages are all spares or idle chats, while the person is away, is emptied and its shown
    /// chats are built again in a fresh process.
    ///
    /// 1. Every chat in it is captured as a hidden idle chat's release captures it (``AgentPageHibernation``), with
    ///    no first frame required; the shown chats keep their frame. Any page kept (unsaved sends, no answer) ends it.
    /// 2. In one main-actor turn the spare pool holds empty, the next Cmd-N's reservation pauses and its page goes,
    ///    the closed chats kept for Reopen Closed are torn down, and every chat lets go of its page (its tab keeps its
    ///    session and wake state). The shown panes draw the chat's frame meanwhile.
    /// 3. Once the old renderer exited (at most ``AgentPageRetirer/delay`` plus ``CEFChatRendererRecycle/exitLimit``),
    ///    each pane still selecting its chat shows it again through the normal show path, and the pools refill.
    /// 4. ``recycleSettleDelay`` later one notice in `app.hibernation` gives the resident size before and after.
    ///
    /// Started unless `CMUX_NEXT_CHAT_RENDERER_RECYCLE=0` (``AppServices/startHibernation(settings:)``).
    func startRendererRecycle(services: AppServices) {
        recycleServices = services
        services.cache.cef.afterPageRendererChecks { [weak self] in await self?.checkChatRenderer() }
    }

    /// How long after the rebuild the fresh renderer's resident size is read (the bench's chats draw within 2 s).
    static let recycleSettleDelay: Duration = .seconds(10)

    /// One renderer check ended: recycles the first chat renderer that is due and may go.
    func checkChatRenderer() async {
        guard !recycleRunning, let services = recycleServices, let tabs = services.madeAgentTabs else { return }
        let agentPages = self
        let cef = services.cache.cef
        let all = cef.rendererPages
        let chatRenderers = Set(all.filter { $0.origin == CEFChatRendererRecycle.chatOrigin }.compactMap(\.rendererClients.first))
        guard !chatRenderers.isEmpty else { return }
        recycleRunning = true
        defer { recycleRunning = false }
        for renderer in chatRenderers.sorted() {
            guard let sample = await ChromiumHelperProcess.renderer(client: renderer),
                  recycleState.isDue(renderer: renderer, resident: sample.resident, now: .now, live: chatRenderers) else { continue }
            let pages = cef.rendererPages.filter { $0.rendererClients.first == renderer }
            switch CEFChatRendererRecycle.decide(recycleClassify(pages, tabs: tabs, agentPages: agentPages), personIdle: recyclePersonIdle, shuttingDown: recycleShuttingDown) {
            case .skip(let why):
                logger.info("chat renderer \(renderer) at \(sample.resident >> 20) MB not recycled: \(why, privacy: .public)")
            case .recycle(let release, let show):
                await recycleRenderer(renderer: renderer, pid: sample.pid, before: sample.resident, release: release, show: show, tabs: tabs, agentPages: agentPages)
            }
            return
        }
    }

    private var recyclePersonIdle: Bool {
        CEFChatRendererRecycle.personIdle(secondsSinceInput: recycleInput.secondsSinceLastInput(), appActive: NSApp.isActive)
    }

    private var recycleShuttingDown: Bool { recycleServices?.quit.isQuitting != false || recycleServices?.cache.cef.isShuttingDown != false }

    /// What each page of the renderer is to the recycle, by browser id.
    private func recycleClassify(_ pages: [CEFRendererPage], tabs: AgentTabStore, agentPages: AgentPageHibernation) -> [CEFChatRendererRecycle.Page] {
        guard let services = recycleServices else { return [] }
        let duplicates = AgentTabMap<AgentPaneView>.duplicateIDs(tabs.views.entries.map(\.key))
        var byBrowser: [Int32: CEFChatRendererRecycle.Page] = [:]
        for (key, view) in tabs.views.entries {
            guard let browser = Self.recycleBrowserID(of: view) else { continue }
            let storage = key.relaunchStorageKey(duplicateIDs: duplicates)
            let newTab = view.model.newTab != nil || tabs.newTabPages[key] != nil
            let reserved = tabs.tabStores[key] === services.daemon.store && tabs.tabStores[key]?.reservedWorkspace?.tabKey == key.key && view.isUntouchedNewTab
            byBrowser[browser] = CEFChatRendererRecycle.tabPage(
                key: storage, newTab: newTab, reservedUntouched: reserved, exemption: newTab ? nil : agentPages.recycleExemption(storage),
                shown: AgentPaneHibernationCapture(view: view).isOnScreen, inSight: AgentPaneHibernationCapture(view: view).isInSight)
        }
        for view in services.newTabSpares.spares + tabs.retirer.keptPages.map({ $0.view }) {
            if let browser = Self.recycleBrowserID(of: view) { byBrowser[browser] = .spare }
        }
        return pages.map { page in
            if page.origin != CEFChatRendererRecycle.chatOrigin { return .keeps("a page of \(page.origin)") }
            return byBrowser[page.browserID] ?? .keeps("a page no tab or pool holds")
        }
    }

    private static func recycleBrowserID(of view: AgentPaneView) -> Int32? { (view.chromiumPage as? CEFPageChromiumPage)?.tab.browserID }

    private func recycleRenderer(renderer: Int32, pid: Int32, before: Int, release: [String], show: [String],
                         tabs: AgentTabStore, agentPages: AgentPageHibernation) async {
        // 1. Capture every chat; one kept ends the recycle.
        var captured: [(key: String, page: AgentPaneView, wake: AgentPaneWakeState?, frame: CGImage?, size: NSSize)] = []
        var kept: String?
        for key in release {
            guard let capture = await agentPages.captureForRecycle(key, frame: show.contains(key)) else { kept = "\(key) went"; break }
            captured.append((key, capture.page, capture.wake, capture.frame, capture.size))
            if let reason = capture.kept { kept = "\(key) kept: \(reason)"; break }
            // A shown chat with no frame would leave its pane empty until the rebuild.
            if show.contains(key), capture.frame == nil { kept = "\(key) has no frame"; break }
        }
        // The captures awaited: everything is read again.
        if kept == nil, !recyclePersonIdle { kept = "the person came back" }
        if kept == nil, recycleShuttingDown { kept = "shutting down" }
        if kept == nil, let moved = captured.first(where: { agentPages.hibernationPage($0.key) !== $0.page || agentPages.recycleExemption($0.key) != nil }) { kept = "\(moved.key) changed" }
        guard kept == nil, let services = recycleServices else {
            for capture in captured { agentPages.dropReleasedFrame(capture.key) }
            agentPages.replan() // the captures thawed them
            recycleState.aborted(at: .now)
            return logger.info("chat renderer \(renderer) at \(before >> 20) MB not recycled: \(kept ?? "", privacy: .public)")
        }

        // 2. One turn: nothing makes a page in the old renderer, and every page in it goes.
        let panes: [(tab: String, pane: PaneController, frame: CGImage?, size: NSSize)] = captured.compactMap { capture in
            let tab = AgentTabKey(relaunchStorageKey: capture.key).key
            guard show.contains(capture.key), let pane = services.cache.presenter(of: tab) as? PaneController else { return nil }
            return (tab, pane, capture.frame, capture.size)
        }
        let store = services.daemon.store
        let wasPaused = store.reservationPaused
        services.newTabSpares.holdEmpty()
        store.reservationPaused = true
        services.windows.controllers.forEach { $0.reservedContent.drop() }
        tabs.releaseReservedWorkspace(on: store, .recycle)
        tabs.retirer.dropKept()
        var released = 0
        for capture in captured where agentPages.letGoForRecycle(capture.key, page: capture.page, wake: capture.wake) { released += 1 }
        for shown in panes where shown.pane.currentTabKey == nil {
            shown.pane.leftEmptyByMove = false // a first visit during the wait would build the page in the old renderer
            guard let frame = shown.frame else { continue }
            shown.pane.view.showLaunchImage(NSImage(cgImage: frame, size: shown.size))
            shown.pane.view.launchImageMayClear = { false } // the rebuild's own frame replaces it
        }

        // 3. The old renderer exits once its last page closed (the retirer closes them after its delay).
        let exited = await ChromiumHelperProcess.waitForExit(pid, limit: AgentPageRetirer.delay + CEFChatRendererRecycle.exitLimit)
        for shown in panes where shown.pane.currentTabKey == nil {
            if shown.pane.stripModel.selectedID?.rawValue == shown.tab, !recycleShuttingDown {
                services.presentation.showNow(shown.pane)
            } else {
                shown.pane.view.clearLaunchImage()
            }
        }
        services.newTabSpares.endHold()
        store.reservationPaused = wasPaused
        if !wasPaused { services.windows.controllers.forEach { $0.reservedContent.fill() } }
        recycleState.recycled(at: .now)

        // 4. The fresh renderer's size once its chats drew.
        let shownCount = panes.count
        recycleSettle.schedule(after: Self.recycleSettleDelay) { @MainActor [weak self] in
            await self?.recycleSettled(before: before, released: released, shown: shownCount, exited: exited)
        }
    }

    private func recycleSettled(before: Int, released: Int, shown: Int, exited: Bool) async {
        guard let cef = recycleServices?.cache.cef,
              let renderer = cef.rendererPages.first(where: { $0.origin == CEFChatRendererRecycle.chatOrigin })?.rendererClients.first,
              let sample = await ChromiumHelperProcess.renderer(client: renderer) else {
            return logger.notice("chat renderer recycled before=\(before >> 20) MB after=none released=\(released) shown=\(shown) exited=\(exited)")
        }
        recycleState.settled(renderer: renderer, resident: sample.resident)
        logger.notice("chat renderer recycled before=\(before >> 20) MB after=\(sample.resident >> 20) MB released=\(released) shown=\(shown) exited=\(exited)")
    }
}
