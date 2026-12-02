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
        // A Mac tab that shows a Cloud chat in place (CloudFrontedChats) draws that chat's page, and its files and machine are the chat's.
        let front = services.agentTabs.frontedChats.front(of: AgentTabKey(machine: pane.daemon.machineID, key: key)), chat = front?.key ?? key, machine = front?.machine ?? pane.daemon.machineID
        let deferred = (services.agentTabs.existingView(chat, machine: machine) == nil && pane.defersPageUntilFrame(key)) || services.agentTabs.deferAtLaunch( // no page before the first frame: its last frame until then
            chat, machine: machine, reveal: services.launchReveal, focusedPane: focused, pane: pane.paneKey,
            focusedDraws: focused.flatMap { key in pane.workspace?.panes.values.first { $0.paneKey == key } }?.showsLiveTerminal ?? false
        ) { [weak pane] in if let pane, pane.currentTabKey == key { pane.showSelected() } }
        if deferred {
            prepareChromiumForRestoredSelection(key)
            drawLastPage(key, until: nil)
            return nil
        }
        guard let view = services.agentTabs.view(for: chat, machine: machine, leaving: pane.stripModel.selectedID?.rawValue == key ? pane : nil) else { // the pane leaves the tab that it shows only for its selected tab (a hover load leaves nothing); for a Cloud chat in place `leaving` has no effect: only a New Tab tab of this Mac takes an idle page
            if let notice = services.agentTabs.notice(for: chat, machine: machine) { return .notice(notice) }
            if let front { return .notice(CloudFrontedChats.unavailableNotice(for: AgentTabKey(machine: pane.daemon.machineID, key: key), front: front, services: services)) }
            drawLastPage(key, until: nil); return nil // no view yet (the first frame, before the daemon's tree): its last page, which the view that comes keeps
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
        view.model.onEditorsList = { [weak pane] in pane?.services.editorCatalog.pageList() ?? ["default": NSNull(), "others": [Any]()] }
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
        }; view.model.onOpenCloudPreview = { [weak pane, weak view] port in guard let pane, let view, let remote = pane.services.agentTabs.remoteMachineID(of: chat, machine: machine), let session = pane.services.machines.session(remote) else { return false }; let inventory = try await CloudHandlers.refreshPreviews(session, CloudPortNames(session, port: port), AppActionContext(services: pane.services)); guard let preview = inventory.previews.first(where: { $0.port == port }), pane.services.agentTabs.remoteMachineID(of: chat, machine: machine) == remote else { return false }; return view.model.onOpenPreview?(try preview.browserURL(path: "/")) ?? false }
        // A Cloud chat's Claude sign-in page, in a tab whose localhost is the chat's machine.
        view.model.onOpenSignInOnMachine = { [weak pane] url in pane.flatMap { $0.services.chatSignIn.opener(for: url, callbackPort: AgentPaneSignInPage.callbackPort(url), agentTab: chat, from: $0) } }
        if !view.model.hasPainted { drawLastPage(key, until: view) }
        // A hold that gives up on the page before it paints (a workspace switch's two frames) asks for its picture again.
        view.drawsLastPage = { [weak pane, weak view] in guard let pane, let view, pane.currentTabKey == key else { return false }; if pane.view.launchImageView == nil { AgentTabContent(pane: pane).drawLastPage(key, until: view) }; return pane.view.launchImageView != nil }
        if view.model.newTab != nil { AgentPaneNewTabFrame.shared.capture(view, in: pane.view.contentHost); BenchSpans.mark(view.superview is PageOffscreenParking ? "newTab.show.parked" : "newTab.show") }
        if view.model.hasPainted, view.superview is PageOffscreenParking { coverMove(of: view) }
        AgentReplySites(services: services).wire(view.model.replyLinks)
        return .agent(view)
    }

    /// The first frame can draw the saved picture while the selected chat's Chromium keychain is prepared.
    private func prepareChromiumForRestoredSelection(_ key: String) {
        let services = pane.services
        guard services.launchReveal.pages.holds, services.daemon.store.isProvisional,
              let launchWindow = services.windows.launchWindowID, pane.state?.id == launchWindow,
              pane.isFocusedInWorkspace, pane.stripModel.selectedID?.rawValue == key,
              services.settings?.snapshot.browserDefaultEngine == .chromium, AgentPaneTunables.chromium.value,
              !services.crashRecovery.recovery.isSafeRestart,
              !WebDevOverride.current.isActive, !WebProjection.shared.isActive else { return }
        services.cache.cef.prepareKeychainForRestoredChat()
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
        let newTabFrame = { view?.model.newTab == nil ? nil : AgentPaneNewTabFrame.shared.image(size: paneView.contentHost.bounds.size, appearance: paneView.launchImageAppearance) }
        let saved = { images.takeCovering(images.slot(key, machine: pane.daemon.machineID), newTab: newTab, size: paneView.contentHost.bounds.size, appearance: paneView.launchImageAppearance, in: paneView) }
        let image = { saved() ?? newTabFrame() }
        if paneView.launchImageView == nil, let image = image() { paneView.showLaunchImage(image) } else if paneView.launchImageView == nil {
            // Built while the saved pages still decode: the page once they have, if this pane still shows the chat unpainted.
            images.whenReadEnds(images.slot(key, machine: pane.daemon.machineID)) { [weak pane] in guard let pane, pane.currentTabKey == key, pane.view.launchImageView == nil else { return }; let view = pane.services.agentTabs.existingView(key, machine: pane.daemon.machineID); if view?.model.hasPainted != true { AgentTabContent(pane: pane).drawLastPage(key, until: view) } }
        }
        guard let imageView = paneView.launchImageView, let view else { return }
        view.standOverPicture(); view.holdChromiumPageUntilPainted(rebuilt: pane.services.agentTabs.rebuiltAway.remove(key) != nil) // a Chromium New Tab page, or a chat built again for its renderer, draws over the picture only whole, once it painted
        paneView.onLaunchImageCleared = { [weak view] in
            view?.pictureBelowWent()
        }
        view.whenPageShowsOverPicture { [weak paneView, weak imageView] in if let imageView { paneView?.raiseLaunchImage(ifShowing: imageView) } } // over the page as it shows, until the window drew it
        // The image's limit takes it only once the page has drawn (a chat read at launch can take longer: the frame it would hand the pane
        // to is empty) and the window shows it in place (the frames after the page's paint showed an empty pane).
        paneView.launchImageMayClear = view.clearPictureWhenShown(limit: paneLaunchImageLimit) { [weak paneView, weak imageView] in
            guard let imageView else { return }
            paneView?.clearLaunchImage(ifShowing: imageView)
        }
    }

    /// A parked spare taken into this pane draws nothing until WebKit renders it in its new place
    /// (2-5 frames of an empty pane after Cmd-N, cx-21zkz): the New Tab frame shows under it, and
    /// the page stays clear, until its next frame there. Its own parked frame first, at the size it shows at.
    private func coverMove(of view: AgentPaneView) {
        let paneView = pane.view
        let size = pane.services.newTabSpares.openingSize(of: view) ?? paneView.contentHost.bounds.size
        view.coverMove(in: paneView, size: size, limit: paneLaunchImageLimit, mark: { BenchSpans.mark($0) })
    }
}
