import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemonService
import typealias CmuxNextBridge.StripTabID
import typealias CmuxNextDaemon.SurfaceID
import CmuxNextIcons
import CmuxNextPages
import CmuxNextSettings

typealias FileTreePageProvider = CmuxNextPages.FileTreePageProvider

extension InternalPageID {
    /// The Files tree beside a chat (cx-p4rt).
    nonisolated static let files = InternalPageID(rawValue: "files")
}

/// Owns the Files tabs (cx-p4rt): `cmux-page://cmux.files/` pages, one per tab, each showing one
/// folder as a tree (``FileTreePageProvider``). The chat header's Files quick action opens one beside
/// the chat on the chat's folder (``openBeside(folder:chat:target:link:)``, AgentChatSplitToggles); it
/// is off by default until the page is styled, so a person adds it from the header's right-click menu.
/// The daemon keeps only a store tab's page, so a tab restored after a relaunch has no folder and
/// says to open Files from the chat again.
final class FileTreePageService: InternalPageProvider {
    private struct Tab {
        var folder: URL?
        var link: AgentPaneGitLink?, machine: DaemonService?
        var page: PageWebView?
    }

    /// Weak: AppServices owns this service (ViewerService's lazy page services); after it is gone every entry point returns.
    private weak var services: AppServices?
    private var tabs: [String: Tab] = [:]

    init(services: AppServices) {
        self.services = services
    }

    var page: InternalPageID { .files }
    var title: String { FileTreeStrings.title }
    var symbol: String { "folder" }
    var icon: IconName? { .folder }

    func title(for key: String) -> String { tabs[key]?.folder?.lastPathComponent ?? title }

    /// Opens a Files tab on `folder` where an agent's diff opens beside chat tab `chat`
    /// (AgentBesidePlacement): in tab `target`'s column, or with no target in a new column right of
    /// the chat. A person clicked it, so the tab takes the focus. `link` reads the folder on the
    /// chat's own machine; `machine`: the folder is that machine's (a Cloud chat's path chip), never looked up here.
    func openBeside(folder: URL, chat: String, target: String?, link: AgentPaneGitLink?, machine: DaemonService? = nil) {
        guard let services, let pane = pane(showing: target ?? chat) else { return }
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: target ?? chat), origin: .user)
        invocation.besideCaller = true
        invocation.newColumnBeside = target == nil
        invocation.besideTakesFocus = true
        let created = AgentBesidePlacement.placed(invocation, in: pane, then: nil)
        let key = LocalPageTab.makeKey(.files)
        tabs[key] = Tab(folder: folder, link: link, machine: machine.flatMap { $0.isLocal ? nil : $0 })
        if let window = services.windowController(showing: pane),
           services.pages.openStoreTab(.files, in: pane, window: window, focus: false, key: key, created: created) != nil {
            return
        }
        services.pages.open(.files, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue,
                            window: services.windowController(showing: pane), key: key)
        pane.apply(pane.snapshot())
    }

    /// Opens a Files tab on `folder` in place inside `pane` (replacing a split's New Tab surface).
    func openInPane(folder: URL, in pane: PaneController, link: AgentPaneGitLink?, machine: DaemonService? = nil, created: (@MainActor (SurfaceID) -> Void)? = nil, fallbackClose: (@MainActor () -> Void)? = nil) {
        guard let services else { return }
        let key = LocalPageTab.makeKey(.files)
        tabs[key] = Tab(folder: folder, link: link, machine: machine.flatMap { $0.isLocal ? nil : $0 })
        if let window = services.windowController(showing: pane), services.pages.openStoreTab(.files, in: pane, window: window, focus: true, key: key, created: created) != nil { return }
        services.pages.open(.files, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue, window: services.windowController(showing: pane), key: key)
        pane.apply(pane.snapshot()); fallbackClose?()
    }

    /// The pane of any window whose strip holds tab `id`.
    private func pane(showing id: String) -> PaneController? {
        guard let services else { return nil }
        for window in services.windows.controllers {
            if let pane = window.content?.panes.values.first(where: { $0.stripModel.tab(StripTabID(id)) != nil }) { return pane }
        }
        return nil
    }

    // MARK: InternalPageProvider

    func makeView(for key: String, in window: WindowController?) -> NSView {
        guard let services else { return NSView() }
        var tab = tabs[key] ?? Tab()
        let link = tab.link, onMachine = tab.machine != nil
        let fileAccess = services.viewers.editorPages.machineFiles(on: tab.machine, noFollow: onMachine)
        // The session host's remote reads, typed here: inside the initializer's argument list these closures
        // (through Optional.map) had no contextual type, and the compiler failed to diagnose the expression.
        var listRemote: (@MainActor (URL) async throws -> Data?)?
        var reachesThroughLink: (@MainActor (String) async -> Bool)?
        if let git = link {
            listRemote = { (dir: URL) async throws -> Data? in
                do {
                    let data: Data = try await git.read("git.files.list", params: ["path": .string(dir.path)])
                    return data
                } catch {
                    if onMachine { throw PageError(code: "cmux.files.unavailable", message: FileTreeStrings.unavailable, retryable: true) }
                    return nil
                }
            }
            reachesThroughLink = { (path: String) async -> Bool in await git.reachesThroughLink(path) }
        }
        let provider = FileTreePageProvider(
            folder: tab.folder, onMachine: onMachine, files: fileAccess,
            noFolderMessage: FileTreeStrings.noFolder, unavailableMessage: FileTreeStrings.unavailable,
            listRemote: listRemote,
            reachesThroughLink: reachesThroughLink
        ) { [weak self] file in
            guard let self else { return FileTreeStrings.unavailable }
            return await self.open(file, from: key)
        }
        let native = AppPageNativeProvider(services: services, page: .files)
        let routes = [PageRoute(prefix: "cmux.files.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]
        guard let page = PageWebView(descriptor: .files, routes: routes) else { return NSView() }
        native.anchor = { [weak page] in page }
        tab.page = page
        tabs[key] = tab
        return page
    }

    func tabClosed(_ key: String) {
        tabs.removeValue(forKey: key)?.page?.close()
    }

    /// Opens `file` from tab `key`'s tree in the file pages (FilePageOpener), in its pane (a machine's there, through no symlink); nil, or why not.
    private func open(_ file: URL, from key: String) async -> String? {
        guard let services else { return FileTreeStrings.unavailable }
        guard let machine = tabs[key]?.machine else { return services.viewers.fileOpener.open(file, in: services.paneController(showingTab: key)) }
        guard let opener = services.viewers.fileOpener as? FilePageOpener, await !services.agentGit.link(for: machine).reachesThroughLink(file.path) else { return FileTreeStrings.unavailable }
        return opener.open(file, on: machine, in: services.paneController(showingTab: key), userChose: true, noFollow: true)
    }
}
