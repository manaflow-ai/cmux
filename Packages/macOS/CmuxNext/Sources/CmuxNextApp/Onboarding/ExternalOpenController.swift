import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextDaemonService
import CmuxNextOnboarding
import CmuxNextSettings

/// Opens what macOS hands cmux as the default browser, the `ssh:` and
/// `x-man-page:` handler, a file's opener, Handoff or the Finder service: a tab in
/// the current window's focused pane (never Chief's Home workspace), per `ExternalOpenRouter`. A link in
/// this build's scheme (`cmux://tab/…`) runs `link.open`, the one path every
/// link takes. Requests that arrive before a window has content (a cold
/// launch by a link) wait and run when the first window shows its workspace.
@MainActor
final class ExternalOpenController {
    unowned let services: AppServices
    let router: ExternalOpenRouter
    private(set) var pending: [ExternalOpenRoute] = []
    /// The `ssh://` link question: acpmux peers and saved SSH machines are known hosts, and
    /// "Always allow this host" writes `ssh.linkAllowedHosts` (Settings > Privacy and Security).
    private(set) lazy var sshGate = makeSSHGate()
    /// Files from another app into a chat's composer (``attachToChat(_:from:)``).
    let chatAttach = AgentPaneExternalAttach()

    private func makeSSHGate() -> ExternalLinkGate {
        let services = services
        return ExternalLinkGate(
            knownHosts: { @MainActor [weak services] in
                let saved = services?.machines.ssh.map(\.host.destination.host) ?? []
                guard let socket = AgentLaneStore.shared.socketPath,
                      let peers = try? await AcpmuxPeerList(socketPath: socket).peers(deadline: .seconds(1)) else { return saved }
                return saved + peers.map(\.name) + ExternalLinkGate.peerHosts(peers.compactMap(\.url))
            },
            allowedHosts: { @MainActor [weak services] in services?.settings.map { SSHLinkHostsSetting().hosts(in: $0.snapshot.root) } ?? [] },
            rememberHost: { @MainActor [weak services] host in
                do { try await services?.settings?.allowSSHLinkHost(host) } catch {
                    services?.daemon.logger.error("always allow ssh link host failed: \(String(describing: error), privacy: .public)")
                }
            },
            askSSH: { @MainActor target, window in await ExternalLinkGate.ask(target, in: window) })
    }

    init(services: AppServices) {
        self.services = services
        // Cloud auth's own matcher, so every callback form it accepts (host or path) reaches sign-in, never `link.open`.
        let auth = services.cloud.auth
        router = ExternalOpenRouter(linkScheme: services.linkScheme, isAuthCallback: { auth.isCallback($0) })
        chatAttach.retry = { [weak self] urls, claimed in self?.attachToChat(urls, from: claimed) } // files whose chat was not made go again
    }

    /// Returns false for a URL cmux does not open (the caller refuses it).
    @discardableResult
    func open(_ url: URL) -> Bool {
        let route = router.route(url)
        guard route != .unsupported else { return false }
        perform(route)
        return true
    }

    /// A web link from inside cmux (a feed item): never a file or a command.
    @discardableResult
    func openWebLink(_ url: URL) -> Bool {
        let route = router.routeWebLink(url)
        guard route != .unsupported else { return false }
        perform(route)
        return true
    }

    /// A web page continued from another device (Handoff). False for any
    /// other activity (macOS then reports it could not continue).
    func continueActivity(type: String, webpageURL: URL?) -> Bool {
        let route = router.route(continuing: type, webpageURL: webpageURL)
        guard route != .unsupported else { return false }
        perform(route)
        return true
    }

    /// The route every door from another app takes to put files into an agent chat as an unsent
    /// draft (an image opened with cmux, the Send to cmux Chat service; a capture shortcut and the
    /// Share menu later): the focused agent chat of the current window, else the one focused most
    /// recently there, else a new agent chat, brought forward with its composer focused
    /// (``AgentPaneExternalAttach``). `source`: the bundle id of the app they came from, when known; a
    /// file's own metadata (a screenshot's) still names its source first.
    func attachToChat(_ urls: [URL], from source: String?) {
        guard !urls.isEmpty else { return }
        perform(.attachImages(urls, from: source))
    }

    /// Capture Screenshot to Chat and `chat.capture.toChat`: a screenshot into this route (``CaptureToChat``).
    var captureToChat: CaptureToChat { CaptureToChat(route: chatAttach, onPermissionDenied: { [weak self] in ScreenshotToChat.presentPermissionDenied(in: self?.services.windows.active?.window ?? self?.services.keyWindowSource(), noActivate: self?.services.environment.noActivate ?? false) }) { [weak self] in self?.attachToChat($0, from: $1) } }

    /// Finder service "New cmux Tab Here" with the selected paths.
    func newTabHere(_ paths: [String]) {
        for path in paths { perform(router.newTabHere(path)) }
    }

    /// Workspace services: a new workspace (in the current window, or a new
    /// one) whose terminal starts in the folder.
    func newWorkspace(at path: String, newWindow: Bool) {
        guard case .terminal(let cwd, _) = router.newTabHere(path), case let windows = services.windows else { return }
        let target = newWindow ? UUID().uuidString.lowercased() : windows.targetWindow(preferring: windows.active?.state.id)
        let logger = services.daemon.logger
        Task {
            do {
                _ = try await windows.createWorkspace(WorkspaceSpawn(opening: cwd), into: target)
            } catch {
                logger.error("create workspace failed: \(String(describing: error), privacy: .public)")
            }
        }
        if !services.environment.noActivate { NSApp.activate() }
    }

    func perform(_ route: ExternalOpenRoute) {
        let windows = services.windows
        guard let controller = windows.active else {
            park(route, why: "no window")
            if windows.restored, windows.controllers.isEmpty { windows.reopenOrCreateWindow() }
            return
        }
        // The user opened it from another app: a window on a top page (Home)
        // shows a workspace so the tab shows, as a shown internal page does.
        // Without this the open waited until the user left Home.
        controller.leaveTopPage()
        // A Home (the store's or a window's own) keeps its layout (#27897, #38063): its focused pane is the chat's pinned
        // dock, which moves a tab made there into a new column beside it. A tab from another app
        // opens in a workspace of the person's instead, as from the Home page. A link in this
        // build's scheme runs `link.open`, which places what it shows itself (a Chief session on Home).
        let leavesHome: Bool
        if case .deepLink = route { leavesHome = false } else { leavesHome = true }
        let onHome = { leavesHome && controller.showsHomeWorkspace }
        if controller.focusedPane == nil || onHome(), !controller.showOpenableWorkspace() { createWorkspaceForPending(in: controller) }
        guard let pane = controller.focusedPane, !onHome() else { return park(route, why: onHome() ? "home shown" : "no pane") }
        // Routes parked for a pane run first, in order, once one can take them: a cold launch's open
        // that missed the content flushes was otherwise parked for good (screenshot-into-chat "lost").
        // Not from Home, where a parked non-link route would park again under a deep link.
        if !pending.isEmpty, !controller.showsHomeWorkspace {
            let routes = pending + [route]
            pending = []; chatAttach.parked(files: nil)
            return routes.forEach(perform)
        }
        if case .deepLink(let url) = route {
            // The user clicked it in another app: their run, which brings
            // cmux forward. Agent links are addresses published in public
            // trailers (opaque `?id=aid-…` ones too), so they must not put an agent
            // composer or terminal under the next keystroke from the opening app.
            let isAgent = DeepLink.opensAgentChat(url, linkScheme: services.linkScheme)
            var arguments: [String: ActionValue] = ["url": .string(url.absoluteString)]
            if isAgent { arguments["background"] = .bool(true) }
            services.registry.perform("link.open", invocation: ActionInvocation(arguments: arguments))
            // `background` also means no app activation: bringing cmux to the
            // front here would put the previously focused agent input back
            // under the next keystroke from the opening app.
            if isAgent { return }
        } else {
            deliver(route, to: pane)
            windows.bringToFront(controller)
        }
        if !services.environment.noActivate { NSApp.activate() }
    }

    /// A workspace being created to hold what opens while a window lists only Home; its content runs the queue (`flush`).
    private var creatingWorkspace = false
    private func park(_ route: ExternalOpenRoute, why: String) { pending.append(route); chatAttach.parked(files: route.attachedFiles, why: why) } // logged, read back

    private func createWorkspaceForPending(in controller: WindowController) {
        guard !creatingWorkspace, case let windows = services.windows else { return }
        creatingWorkspace = true
        let target = windows.targetWindow(preferring: controller.state.id)
        let logger = services.daemon.logger
        Task { [weak self] in
            do {
                _ = try await windows.createWorkspace(WorkspaceSpawn(), into: target)
                self?.creatingWorkspace = false
                // The window may still show Home or not have mounted the workspace's pane: run the queue
                // (it shows the made workspace; its first pane's mount runs the rest).
                self?.flush()
            } catch {
                logger.error("create workspace for an opened file failed: \(String(describing: error), privacy: .public)")
                self?.creatingWorkspace = false
            }
        }
    }

    /// A window installed its content, or a workspace made for the queue was created: run what waited for one. No pane yet (Home shown as a top page)
    /// shows the made workspace, whose first pane's mount runs it; else an open waited for the next door's `perform` (screenshot-into-chat "late").
    func flush() {
        guard !pending.isEmpty, let controller = services.windows.active else { return }
        guard controller.focusedPane != nil else { return _ = controller.showOpenableWorkspace() }
        let routes = pending; pending = []; chatAttach.parked(files: nil); routes.forEach(perform)
    }

    private func deliver(_ route: ExternalOpenRoute, to pane: PaneController) {
        switch route {
        case .browserTab(let url): pane.newBrowserTab(url: url)
        case .terminal(let cwd, let command): pane.newTerminalTab(cwd: cwd, typing: command.map { $0 + "\n" })
        // Any page can open `ssh://host`: an unknown host asks first (ExternalLinkGate).
        // The question shows in the pane's window, and Connect opens the terminal in that pane.
        case .ssh(let target):
            let window = pane.view.window
            Task { [weak pane] in
                await sshGate.openSSH(target, in: window) {
                    guard let pane, pane.view.window != nil else { return false }
                    pane.newTerminalTab(cwd: nil, typing: target.command + "\n")
                    return true
                }
            }
        // The one file path every opener takes (Open File..., `file.open`); a refusal shows its reason.
        case .file(let url): services.viewers.openFile(url, in: pane, markdown: false)
        case .shareLink(let url): AgentShareLinks(host: services).open(url) { [weak pane] in pane?.newBrowserTab(url: $0) }
        case .macScreen(let device): services.macScreenTabs.open(services.macScreenPages.record(forDevice: device, requesting: .view), in: pane.workspace?.pageTabPane(from: pane) ?? pane, focus: true, byPerson: true)
        case .attachImages(let urls, let source):
            // The pane's chat, else the one shown in the workspace's most recently focused pane; a New Tab page is no chat; a chat not made answers nil, so its files go with the next.
            let recent = pane.workspace.map { content in content.recentPanes.compactMap { content.panes[$0] } } ?? []
            let target = ([pane] + recent).lazy.compactMap { candidate in candidate.shownChat.map { (pane: candidate, view: $0) } }.first
            let shown = target?.pane ?? pane, tabs = services.agentTabs, machine = pane.daemon.machineID
            chatAttach.attach(urls, claimed: source, target: target?.view, openChat: { made in
                pane.openAgentTab(seed: pane.agentSeedFromSelectedTab(), then: { made(tabs.existingView($0, machine: machine) ?? tabs.view(for: $0, machine: machine)) }, failed: { made(nil) })
            }, show: { [weak shown, services] view in
                // The pane that shows the chat: a new one may have been placed beside the pane it opened from.
                guard let shown, case let pane = shown.workspace?.panes.values.first(where: { $0.shownChat === view }) ?? shown,
                      let key = pane.currentTabKey else { return }
                _ = services.registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), origin: .user).onMachine(pane.daemon.isLocal ? nil : pane.daemon.machineID))
            })
        case .deepLink, .unsupported: return
        }
    }
}

/// The Finder services (`NSServices` in Info.plist): New cmux Tab Here,
/// New cmux Workspace Here, New cmux Window Here. AppKit calls these with
/// the selected folders or files (a file opens in its folder). Send to cmux
/// Chat takes images: files, or a picture another app selected.
@MainActor
final class CmuxServicesProvider: NSObject {
    private let open: ExternalOpenController

    init(open: ExternalOpenController) {
        self.open = open
    }

    @objc(newTabHere:userData:error:) func newTabHere(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        open.newTabHere(Self.paths(pasteboard))
    }

    @objc(openTab:userData:error:) func openTab(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        for path in Self.paths(pasteboard) { open.newWorkspace(at: path, newWindow: false) }
    }

    @objc(openWindow:userData:error:) func openWindow(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        for path in Self.paths(pasteboard) { open.newWorkspace(at: path, newWindow: true) }
    }

    /// Send to cmux Chat: the image files selected (in Finder), else the picture the app selected
    /// (PNG or TIFF data, kept as a file under Chat Uploads), go into an agent chat's composer
    /// (``ExternalOpenController/attachToChat(_:from:)``), named as coming from the app that sent them.
    @objc(sendToChat:userData:error:) func sendToChat(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        // The service's caller is still the frontmost app: cmux is not activated until the route runs.
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, files = AgentPaneDroppedPaths.imageFiles(Self.paths(pasteboard))
        if !files.isEmpty { return open.attachToChat(files, from: source) }
        guard let picture = AgentPaneDroppedPaths.imageData(on: pasteboard), let folders = ChatUploadFolders.standard else { return }
        Task { [open] in if let saved = await AgentPaneDroppedPaths.save(picture.data, ext: picture.ext, in: folders) { open.attachToChat([saved], from: source) } } // task-owner: one write of the service's picture
    }

    /// File URLs, legacy filename lists, or absolute paths as plain text.
    static func paths(_ pasteboard: NSPasteboard) -> [String] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.map(\.path)
        }
        if let names = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String], !names.isEmpty {
            return names
        }
        return (pasteboard.string(forType: .string) ?? "").split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("/") }
    }
}

extension PaneController {
    /// The agent chat this pane shows, not a New Tab page; nil for any other tab.
    var shownChat: AgentPaneView? {
        guard case .agent(let view) = currentContent, view.model.newTab == nil else { return nil }
        return view
    }
}

extension WindowController {
    /// Whether the window shows a Home as a workspace: the store's (`kind == "home"`) or its own (cmux#27880, #38063).
    var showsHomeWorkspace: Bool { content?.workspace.isAnyHome == true }

    /// Shows this window's most recently used workspace that is not a Home (`isAnyHome`),
    /// for something opened from another app while Home is shown. False when
    /// the window lists no other workspace. A workspace whose content is not
    /// installed yet runs the queue when it is (`ExternalOpenController.flush`).
    func showOpenableWorkspace() -> Bool {
        let machines = services.machines
        let members = services.windows.registry.members(of: state.id)
        let openable = { (id: String) -> Bool in
            guard let (workspace, _) = machines.workspace(id: id) else { return false }
            return !workspace.isAnyHome
        }
        guard let id = (state.workspaceRecency + members).first(where: openable) else { return false }
        state.showWorkspace(id)
        showWorkspace(requested: id)
        return true
    }
}
