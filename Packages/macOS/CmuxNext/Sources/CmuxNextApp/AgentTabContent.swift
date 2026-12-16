import CmuxNextActions
import AppKit
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextPages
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
        let deferred = deferColdVisiblePage(key, chat: chat, machine: machine) || (services.agentTabs.existingView(chat, machine: machine) == nil && pane.defersPageUntilFrame(key)) || services.agentTabs.deferAtLaunch( // no page before the first frame: its last frame until then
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
        view.model.onOpenMachineFile = { [weak pane] path in guard let pane, case let tabs = pane.services.agentTabs, tabs.remoteMachineID(of: chat, machine: machine) != nil, let daemon = tabs.daemon(for: tabs.resolvedKey(tabs.tabKey(chat, machine: machine))), !daemon.isLocal, case let link = pane.services.agentGit.link(for: daemon), await !link.reachesThroughLink(path) else { return false }
            if (try? await link.stat(path))?.isFolder == true { pane.services.viewers.fileTrees.openBeside(folder: URL(fileURLWithPath: path, isDirectory: true), chat: chat, target: nil, link: link, machine: daemon); return true }
            return pane.services.linkOpener.openFile(URL(fileURLWithPath: path, isDirectory: false), on: daemon, from: pane, noFollow: true) }
        view.model.shell.machine = { [weak pane] in guard let pane, case let tabs = pane.services.agentTabs, tabs.remoteMachineID(of: chat, machine: machine) != nil, let daemon = tabs.daemon(for: tabs.resolvedKey(tabs.tabKey(chat, machine: machine))), !daemon.isLocal else { return nil }; return pane.services.agentGit.link(for: daemon) } // a Cloud or SSH chat's `!` commands run on its machine
        view.model.onOpenPreview = { [weak pane] url in
            guard let pane else { return false }
            // A clicked link's tab, the hover card's Open: as a link clicked in the chat (LinkOpener.openWeb).
            if let opened = WebPageTab.openGitHub(url, from: pane, services: pane.services) { return opened }
            if url.scheme == "http" || url.scheme == "https" { return pane.services.linkOpener.openWeb(url, from: pane, background: false, reusesTab: true) }
            return pane.services.registry.openAgentPreview(url, pane: pane.paneKey, machineID: machine)
        }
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

    /// Defers a cold visible workspace's first agent page until its first frame has committed.
    /// `isParked` is also true for sidebar companions, so the current workspace and its
    /// off-screen state identify the one cold switch that is actually becoming visible.
    private func deferColdVisiblePage(_ key: String, chat: String, machine: String?, pane: PaneController) -> Bool {
        guard let workspace = pane.workspace,
              workspace.state.workspaceID == workspace.workspace.id,
              !workspace.isOffScreen,
              !workspace.state.isOnScreenBeside(workspace.workspace.id),
              workspace.isParked,
              pane.services.agentTabs.existingView(chat, machine: machine) == nil else { return false }
        let scoped = pane.services.agentTabs.tabKey(chat, machine: machine)
        guard pane.services.agentTabs.launchDeferred.insert(scoped).inserted else { return true }

        @MainActor func showAfterVisibleFrame() {
            guard let workspace = pane.workspace,
                  workspace.state.workspaceID == workspace.workspace.id,
                  !workspace.isOffScreen,
                  !workspace.state.isOnScreenBeside(workspace.workspace.id) else {
                pane.services.agentTabs.launchDeferred.remove(scoped)
                return
            }
            guard workspace.isParked else {
                pane.services.agentTabs.launchDeferred.remove(scoped)
                if pane.currentTabKey == key { pane.showSelected() }
                return
            }
            AfterFrameCommit().run { showAfterVisibleFrame() }
        }
        AfterFrameCommit().run { showAfterVisibleFrame() }
        return true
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
