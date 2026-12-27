import CmuxNextActions
import AppKit
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextRemote
import CmuxNextServer
import CmuxNextTabs
import CmuxNextWakeups
import Foundation

extension PaneContentView: AgentPaneMoveCoverHost {}

/// An agent tab's content in `pane`, with its changed files opening beside
/// it: in a new tab of this pane (the file preview is a browser page on a
/// `file://` URL until the preview surface lands), or in the editor app. Both
/// go through the `file.open` action, the path the palette and `cmux file
/// open` take. A turn's local web page opens in a new browser tab of this
/// pane through `openBrowser`. Its own type, not a PaneController
/// extension: PaneController stays under the god-type budget.
@MainActor
struct AgentTabContent {
    let pane: PaneController

    func content(_ key: String) -> TabContent? {
        let services = pane.services
        let focused = pane.workspace?.focus.state.pane
        let chat = key, machine = pane.daemon.machineID
        judgeAnew(AgentTabKey(machine: machine, key: key))
        let deferred = (services.agentTabs.existingView(chat, machine: machine) == nil && pane.defersPageUntilFrame(key)) || services.agentTabs.deferAtLaunch( // no page before the first frame: its last frame until then
            chat, machine: machine, reveal: services.launchReveal, focusedPane: focused, pane: pane.paneKey,
            focusedDraws: focused.flatMap { key in pane.workspace?.panes.values.first { $0.paneKey == key } }?.showsLiveTerminal ?? false
        ) { [weak pane] in if let pane, pane.currentTabKey == key { pane.showSelected() } }
        if deferred {
            drawLastPage(key, until: nil)
            return nil
        }
        guard let view = services.agentTabs.view(for: chat, machine: machine, leaving: pane.stripModel.selectedID?.rawValue == key ? pane : nil) else {
            if let notice = services.agentTabs.notice(for: chat, machine: machine) { return .notice(notice) }
            drawLastPage(key, until: nil); return nil
        }
        // Set on each show, so a tab moved to another pane opens files there.
        // A file or preview the person clicks in the chat opens beside it (LinkOpener,
        // `layout.linkPlacement`), never over the chat; the external editor keeps its own path.
        view.model.onOpenFile = { [weak pane] url, target, line in
            guard let pane else { return false }
            // A quote from the file's viewer comes back to this chat (viewer-comments-DESIGN.md).
            pane.services.chatQuoteOpeners.noteOpened(url, byAgentTab: chat)
            if target == .tab { return pane.services.linkOpener.openFile(url, from: pane) }
            return pane.services.registry.openAgentFile(path: url.path, target: target, pane: pane.paneKey, machineID: machine, line: line)
        }
        view.model.onEditorsList = { [weak pane] in pane?.services.editorCatalog.pageList() ?? ["default": NSNull(), "others": [Any]()] }; view.onDropFocus = { [weak pane] in pane?.focusContent(source: .mouse) } // a drop on the chat focuses its pane (AgentPaneView+DropFocus.swift)
        if let peer = services.agentTabs.peerName(of: chat, machine: machine) { (view.model.remotePeer, view.model.remoteChat) = (peer, true) }
        view.model.onOpenMachineFile = { [weak pane] path, line in guard let pane, let daemon = pane.services.machines.remoteDaemon(forChat: chat, machine: machine, tabs: pane.services.agentTabs), case let link = pane.services.agentGit.link(for: daemon), await !link.reachesThroughLink(path) else { return false }
            if (try? await link.stat(path))?.isFolder == true { pane.services.viewers.fileTrees.openBeside(folder: URL(fileURLWithPath: path, isDirectory: true), chat: chat, target: nil, link: link, machine: daemon); return true }
            return pane.services.linkOpener.openFile(URL(fileURLWithPath: path, isDirectory: false), on: daemon, from: pane, at: line.map { FilePosition(line: $0) }, noFollow: true) }
        view.model.shell.machine = { [weak pane] in guard let pane, let daemon = pane.services.machines.remoteDaemon(forChat: chat, machine: machine, tabs: pane.services.agentTabs) else { return nil }; return pane.services.agentGit.link(for: daemon) } // a Cloud, SSH, or peer chat's `!` commands run on its machine
        view.model.onOpenPreview = { [weak pane] url in
            guard let pane else { return false }
            // A clicked link's tab, the hover card's Open: as a link clicked in the chat (LinkOpener.openWeb).
            if let opened = WebPageTab.openGitHub(url, from: pane, services: pane.services) { return opened }
            if url.scheme == "http" || url.scheme == "https" { return pane.services.linkOpener.openWeb(url, from: pane, background: false, reusesTab: true) }
            return pane.services.registry.openAgentPreview(url, pane: pane.paneKey, machineID: machine)
        }
        view.model.onOpenMachinePreview = { [weak pane] url in guard let pane, url.isAgentPanePreview, let daemon = pane.services.machines.remoteDaemon(forChat: chat, machine: machine, tabs: pane.services.agentTabs) else { return false }; return await pane.services.chatSignIn.openPreview(url, daemon: daemon, agentTab: chat, chatMachine: machine, from: pane) }
        // A chat's Claude sign-in page, in a tab whose localhost is the chat's machine.
        view.model.onOpenSignInOnMachine = { [weak pane] url in pane.flatMap { $0.services.chatSignIn.opener(for: url, callbackPort: AgentPaneSignInPage.callbackPort(url), agentTab: chat, from: $0) } }
        if !view.model.hasPainted { drawLastPage(key, until: view) }
        // A hold that gives up on the page before it paints (a workspace switch's two frames) asks for its picture again.
        view.drawsLastPage = { [weak pane, weak view] in guard let pane, let view, pane.currentTabKey == key else { return false }; if pane.view.launchImageView == nil { AgentTabContent(pane: pane).drawLastPage(key, until: view) }; return pane.view.launchImageView != nil }
        if view.model.newTab != nil {
            // Attach the omnibar row before `coverMove` reads `topBar.pageFrame` so `movedPageWaits` sees the inset height.
            view.attachOmnibarRow(key: key, machine: pane.daemon.machineID, services: services)
            AgentPaneNewTabFrame.shared.capture(view, in: pane.view.contentHost)
            BenchSpans.mark(view.superview is PageOffscreenParking ? "newTab.show.parked" : "newTab.show")
        }
        if view.arrivesByMove(into: pane.view) { coverMove(of: view) }
        AgentReplySites(services: services).wire(view.model.replyLinks)
        return .agent(view)
    }

    /// The tab's page from the last quit, under the pane until `view`'s
    /// live page paints (`AgentPaneLaunchImages`): a relaunch never shows
    /// an empty agent pane. The image is the pane's first frame, so the
    /// pane's own loading state stays off above it until the image goes.
    private func drawLastPage(_ key: String, until view: AgentPaneView?) {
        let paneView = pane.view
        let images = pane.services.agentTabs.launchImages
        // From the tab's record, so a tab its launch defers (no view yet) is judged as what it is.
        let newTab = view.map { $0.model.newTab != nil } ?? pane.services.agentTabs.isNewTabPage(key)
        // A New Tab page with no saved image of its own draws the last New Tab frame (cx-ec99), one
        // in Chromium too: that page lies outside the window until it painted (``AgentPaneView/holdChromiumPageUntilPainted()``).
        let newTabFrame = { (view?.model.newTab).flatMap { AgentPaneNewTabFrame.shared.cover(size: paneView.contentHost.bounds.size, appearance: paneView.launchImageAppearance, screen: $0) } }
        let saved = { images.takeCoveringPicture(images.slot(key, machine: pane.daemon.machineID), newTab: newTab, size: paneView.contentHost.bounds.size, appearance: paneView.launchImageAppearance, in: paneView) }
        let picture = { saved() ?? newTabFrame() }
        if paneView.launchImageView == nil, let picture = picture() { paneView.showLaunchImage(picture.image, at: picture.page, paneSize: picture.pane) } else if paneView.launchImageView == nil {
            images.whenReadEnds(images.slot(key, machine: pane.daemon.machineID)) { [weak pane] in guard let pane, pane.currentTabKey == key, pane.view.launchImageView == nil else { return }; let view = pane.services.agentTabs.existingView(key, machine: pane.daemon.machineID); if view?.model.hasPainted != true { AgentTabContent(pane: pane).drawLastPage(key, until: view) } }
        }
        guard let imageView = paneView.launchImageView else { return }
        guard let view else { paneView.holdDeferredLaunchImage(ifShowing: imageView); return }
        view.standOverPicture(); view.holdChromiumPageUntilPainted(rebuilt: pane.services.agentTabs.rebuiltAway.remove(key) != nil)
        paneView.onLaunchImageCleared = { [weak view] in view?.pictureBelowWent() }
        view.whenPageShowsOverPicture { [weak paneView, weak imageView] in if let imageView { paneView?.raiseLaunchImage(ifShowing: imageView) } }
        paneView.attachLaunchImageClearGuard(ifShowing: imageView, limit: paneLaunchImageLimit, mayClear: view.clearPictureWhenShown(limit: paneLaunchImageLimit) { [weak paneView, weak imageView] in if let imageView { paneView?.clearLaunchImage(ifShowing: imageView) } })
    }

    /// A parked spare taken into this pane draws nothing until WebKit renders it in its new place
    /// (2-5 frames of an empty pane after Cmd-N, cx-21zkz): the New Tab frame shows under it, and
    /// the page stays clear, until its next frame there. Its own parked frame first, at the size it shows at.
    private func coverMove(of view: AgentPaneView) {
        let paneView = pane.view
        let size = pane.services.newTabSpares.openingSize(of: view) ?? paneTargetTerminalContentSize(pane, addingTab: false) ?? paneView.contentHost.bounds.size
        view.coverMove(in: paneView, size: size, limit: paneLaunchImageLimit, mark: { BenchSpans.mark($0) })
    }
}

/// Tabs of another of the person's Macs that is open here. To show one, by hand, at a restore or after a reconnect, starts
/// nothing on that Mac: a tab whose shell or agent waits there says so, and its button is the person's action.
extension AgentTabContent {
    /// What terminal tab `tab` shows while its shell waits to start on another Mac; nil: its terminal.
    static func parked(_ tab: TabModel, of daemon: DaemonService, in services: AppServices) -> NSView? {
        let tabs = services.agentTabs, key = AgentTabKey(machine: daemon.machineID, key: tab.id)
        guard ServerReach.isJoinedMac(machineID: key.machine) else { return nil }
        // A terminal shown here when its shell ended keeps its last screen, under its own Restart.
        let shows = services.cache.existingTerminal(tab.id)?.validity == daemon.terminalViewValidity(of: tab)
        guard tab.isParked, !shows else { if tabs.notices[key] != nil { tabs.notices[key] = nil }; return nil }
        if let notice = tabs.notices[key] { return notice }
        let readsScreen = daemon.supports(DaemonCapability.attachNoStart.rawValue), restarts = daemon.supports(DaemonCapability.tabRestart.rawValue)
        let view = MachineWaitsView(message: JoinedMachine.terminalWaits(services.machines.machineName(key.machine) ?? key.machine), detail: readsScreen ? nil : JoinedMachine.savedScreenNeedsUpdate,
                                    button: restarts ? JoinedMachine.restartTerminal : nil) { [weak services] in
            _ = services?.registry.perform(TabRestart.action, invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key.key)))
        }
        tabs.notices[key] = view
        let target = TerminalAttachment.Target(surface: tab.surface, terminalResourceID: tab.terminalResourceID, generation: daemon.store.generation)
        view.follows = Task { [weak view, weak services] in // task-owner: the view; it ends with the view, or when the shell runs
            if readsScreen, let endpoint = try? await daemon.endpoint() { view?.show(detail: nil, screen: await ParkedTerminal.savedScreen(of: target, at: endpoint)) }
            await ParkedTerminal.waitWhileParked(key.key, in: daemon.store)
            if !Task.isCancelled, let services { showAgain(key, notice: nil, in: services) }
        }.owned()
        return view
    }

    /// The gate of chat `key`'s page when its machine is another of the person's Macs.
    static func showGate(for key: AgentTabKey, of machine: String, in services: AppServices) -> AgentSessionShowOnly? {
        guard ServerReach.isJoinedMac(machineID: machine) else { return nil }
        if let gate = services.agentTabs.showGates[key] { return gate }
        let gate = AgentSessionShowOnly(reads: services.agentTabs.showGates.first { $0.key.machine == machine }?.value.reads ?? AgentSessionShowReads(), tab: { [weak services] in services.flatMap { services in services.machines.daemon(machine: machine).flatMap { .init(services.agentTabs.resolvedKey(key).key, in: $0.store) } } }, isShown: { [weak services] in
            services?.locateTab(key.key, onMachine: machine).flatMap { services?.paneController(for: $0.1) }.map { $0.currentTabKey == key.key && $0.presence == .visible } ?? false
        }) { [weak services] waits in if let services { chatWaits(key, waits, in: services) } }
        services.agentTabs.showGates[key] = gate; return gate
    }

    /// Chat `key` would start something on its Mac: Show Chat is the way in; its page (with the text typed) stays under it. Nil: the chat opens.
    private static func chatWaits(_ key: AgentTabKey, _ waits: AgentSessionShowOnly.Waits?, in services: AppServices) {
        let old = services.agentTabs.notices[key]; guard let waits else { return old == nil ? () : showAgain(key, notice: nil, in: services) }
        guard old == nil, services.agentTabs.views[key] != nil else { return }
        let why = waits == .asleep ? JoinedMachine.chatAsleep : waits == .protectedFolder ? JoinedMachine.chatFolderProtected : JoinedMachine.chatStateUnknown
        showAgain(key, notice: MachineWaitsView(message: JoinedMachine.chatWaits(services.machines.machineName(key.machine) ?? key.machine), detail: why, button: JoinedMachine.showChat) { [weak services] in
            if let services { services.agentTabs.showGates[key]?.open(); showAgain(key, notice: nil, in: services); services.agentTabs.views[key]?.askAgain() }
        }, in: services)
    }

    /// A chat back on screen: the click's permission ended when it left, and one that waited reads its state again.
    private func judgeAnew(_ key: AgentTabKey) {
        guard pane.currentTabKey != key.key else { return }; pane.services.agentTabs.showGates[key]?.close()
        guard let notice = pane.services.agentTabs.notices[key] as? MachineWaitsView, notice.wasShown, notice.window == nil else { return }
        pane.services.agentTabs.notices[key] = nil
    }

    private static func showAgain(_ key: AgentTabKey, notice: NSView?, in services: AppServices) {
        services.agentTabs.notices[key] = notice
        if let (_, pane) = services.locateTab(key.key, onMachine: key.machine) { _ = services.paneController(for: pane)?.showsAgain(key.key) }
    }
}
