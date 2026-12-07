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

/// Owns Files tabs (`cmux-page://cmux.files/`), backed by ``FileTreePageProvider``. Local tabs
/// persist their folder across relaunches via ``route(for:)`` and ``restore(_:for:)``.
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

    func route(for key: String) -> String? {
        tabs[key]?.machine == nil ? tabs[key]?.folder?.standardizedFileURL.path : nil
    }

    func restore(_ route: String, for key: String) {
        guard tabs[key] == nil, route.hasPrefix("/") else { return }
        let folder = URL(fileURLWithPath: route, isDirectory: true).standardizedFileURL
        tabs[key] = Tab(folder: folder, link: services?.agentGit.local)
    }

    func openBeside(folder: URL, chat: String, target: String?, link: AgentPaneGitLink?, machine: DaemonService? = nil) {
        guard let pane = pane(showing: target ?? chat) else { return }
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: target ?? chat), origin: .user)
        invocation.besideCaller = true; invocation.newColumnBeside = target == nil; invocation.besideTakesFocus = true
        _ = openTab(folder: folder, in: pane, link: link, machine: machine, focus: false, created: AgentBesidePlacement.placed(invocation, in: pane, then: nil))
    }

    func openInPane(folder: URL, in pane: PaneController, link: AgentPaneGitLink?, machine: DaemonService? = nil, created: (@MainActor (SurfaceID) -> Void)? = nil, fallbackClose: (@MainActor () -> Void)? = nil) {
        _ = openTab(folder: folder, in: pane, link: link, machine: machine, focus: true, created: created, fallbackClose: fallbackClose)
    }

    @discardableResult
    func openDropped(folder: URL, in pane: PaneController, placed: (@MainActor (SurfaceID) -> Void)?) -> Bool {
        openTab(folder: folder.standardizedFileURL, in: pane, link: services?.agentGit.local, machine: nil, focus: placed == nil, created: placed, requireStoreTab: placed != nil)
    }

    private func openTab(folder: URL, in pane: PaneController, link: AgentPaneGitLink?, machine: DaemonService?, focus: Bool, created: (@MainActor (SurfaceID) -> Void)?, fallbackClose: (@MainActor () -> Void)? = nil, requireStoreTab: Bool = false) -> Bool {
        guard let services else { return false }
        if machine == nil || machine?.isLocal == true { services.viewers.recents.record(folder, as: .folder) }
        let key = LocalPageTab.makeKey(.files)
        tabs[key] = Tab(folder: folder, link: link, machine: machine.flatMap { $0.isLocal ? nil : $0 })
        if let window = services.windowController(showing: pane), services.pages.openStoreTab(.files, in: pane, window: window, focus: focus, key: key, created: created) != nil { return true }
        guard !requireStoreTab else { tabs.removeValue(forKey: key); return false }
        services.pages.open(.files, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue, window: services.windowController(showing: pane), key: key)
        pane.apply(pane.snapshot()); fallbackClose?()
        return true
    }

    /// The pane of any window whose strip holds tab `id`.
    private func pane(showing id: String) -> PaneController? {
        guard let services else { return nil }
        for window in services.windows.controllers {
            if let pane = window.content?.panes.values.first(where: { $0.stripModel.tab(StripTabID(id)) != nil }) { return pane }
        }
        return nil
    }

    /// Shared Files `PageWebView` builder for both `FileTreePageService` and `FilesPaneService`.
    func makePage(
        folder: URL?,
        onMachine: Bool,
        machine: DaemonService?,
        link: AgentPaneGitLink?,
        initialFile: String? = nil,
        key: String,
        onFolderChanged: @escaping @MainActor (URL) -> Void,
        onOpen: @escaping @MainActor (URL) async -> String?
    ) -> PageWebView? {
        guard let services else { return nil }
        let fileAccess = services.viewers.editorPages.machineFiles(on: machine, noFollow: onMachine)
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
        weak var weakPage: PageWebView?
        var chooseFolder: (@MainActor () async -> URL?)?
        var recentFolders: (@MainActor () async -> [FileTreeRecentFolder])?
        var folderChanged: (@MainActor (URL) -> Void)?
        var startDrag: (@MainActor (URL) -> Bool)?
        if !onMachine {
            chooseFolder = { @MainActor [weak services] () async -> URL? in
                guard let services else { return nil }
                let start = folder?.deletingLastPathComponent() ?? services.viewers.recents.paths(.folder).first.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                return await services.viewers.picker.open(.init(choose: .folders, startDirectory: start, recents: [.folder, .diff]), over: weakPage?.window)?.first
            }
            recentFolders = { @MainActor [weak services] () async -> [FileTreeRecentFolder] in
                guard let services else { return [] }
                return await Self.mergedRecentFolders(services: services)
            }
            folderChanged = { @MainActor [weak services] (next: URL) in
                services?.viewers.recents.record(next, as: .folder)
                onFolderChanged(next)
                if let pane = services?.paneController(showingTab: key) { pane.apply(pane.snapshot()) }
            }
            startDrag = { @MainActor [weak services] (url: URL) -> Bool in
                services?.linkDrags.begin(url, screenPoint: NSEvent.mouseLocation) ?? false
            }
        }
        let provider = FileTreePageProvider(
            folder: folder, onMachine: onMachine, files: fileAccess, initialFile: initialFile,
            noFolderMessage: FileTreeStrings.noFolder, unavailableMessage: FileTreeStrings.unavailable,
            listRemote: listRemote, reachesThroughLink: reachesThroughLink,
            chooseFolder: chooseFolder, recentFolders: recentFolders,
            onFolderChanged: folderChanged, startDrag: startDrag, open: onOpen
        )
        let native = AppPageNativeProvider(services: services, page: .files)
        let routes = [PageRoute(prefix: "cmux.files.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]
        guard let page = PageWebView(descriptor: .files, routes: routes) else { return nil }
        weakPage = page
        native.anchor = { [weak page] in page }
        page.fileDrop = provider.folderDrop(page: page)
        return page
    }

    private static func mergedRecentFolders(services: AppServices) async -> [FileTreeRecentFolder] {
        let local = services.viewers.recents.recentEntries(.folder).map {
            FileTreeRecentFolder(path: $0.path, name: ($0.path as NSString).lastPathComponent, openedAt: $0.openedAt)
        }
        let diffs = await services.viewers.diffPages.recents.list().map {
            FileTreeRecentFolder(path: $0.path, name: $0.name ?? ($0.path as NSString).lastPathComponent, openedAt: $0.openedAt)
        }
        return FileTreeRecentFolder.merge([local, diffs])
    }

    // MARK: InternalPageProvider

    func makeView(for key: String, in window: WindowController?) -> NSView {
        var tab = tabs[key] ?? Tab()
        let onMachine = tab.machine != nil
        guard let page = makePage(
            folder: tab.folder, onMachine: onMachine, machine: tab.machine, link: tab.link, key: key,
            onFolderChanged: { [weak self] next in self?.tabs[key]?.folder = next },
            onOpen: { [weak self] file in
                guard let self else { return FileTreeStrings.unavailable }
                return await self.open(file, from: key)
            }
        ) else { return NSView() }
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
