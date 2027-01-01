import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemonService
import CmuxNextDiff
import typealias CmuxNextBridge.StripTabID
import class CmuxNextDaemon.DaemonStore; import typealias CmuxNextDaemon.SurfaceID
import CmuxNextIcons
import CmuxNextFilesUI; import CmuxNextPages
import CmuxNextSettings

typealias FileTreePageProvider = CmuxNextFilesUI.FileTreePageProvider

extension InternalPageID {
    /// The Files tree beside a chat (cx-p4rt).
    nonisolated static let files = InternalPageID(rawValue: "files")
}

/// Owns Files tabs (`cmux-page://cmux.files/`), backed by ``FileTreePageProvider``. Tabs keep their folder, and
/// its machine, across relaunches via ``route(for:)`` and ``restore(_:for:in:local:)``.
final class FileTreePageService: InternalPageProvider {
    private struct Tab {
        var folder: URL?
        var link: AgentPaneGitLink?, machine: MachineFileTree? // `link`: this Mac's, unused with a machine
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

    func title(forRoute route: String) -> String? { (DiffTabRoute(route)?.root as NSString?)?.lastPathComponent }

    func route(for key: String) -> String? {
        DiffTabRoute.of(root: tabs[key]?.folder?.standardizedFileURL.path, remote: tabs[key]?.machine?.id, chatPatch: nil, saved: nil, restored: nil)?.encoded
    }

    func restore(_ route: String, for key: String, in store: DaemonStore, local: Bool) {
        guard tabs[key] == nil, let shown = DiffTabRoute(route), let root = shown.root, case let machine = machine(shown.machineID) else { return }
        guard local || machine?.daemon?.store === store else { return } // another machine's daemon names only its own folders
        tabs[key] = Tab(folder: URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL, link: services?.agentGit.local, machine: machine)
    }

    private func machine(_ id: String?) -> MachineFileTree? {
        id.map { MachineFileTree(id: $0) { [weak services] id in
            guard let services, let daemon = services.machines.daemon(machine: id), !daemon.isLocal else { return nil }
            return (daemon, services.agentGit.link(for: daemon), services.machines.machineName(id) ?? id)
        } }
    }

    /// A machine connected or left: a tree its machine never listed asks again.
    func machinesChanged() { for tab in tabs.values where tab.machine?.hasListed == false { tab.page?.reload() } }

    func openBeside(folder: URL, chat: String, target: String?, link: AgentPaneGitLink?, machine: DaemonService? = nil) {
        guard let pane = pane(showing: target ?? chat) else { return }
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: target ?? chat), origin: .user)
        invocation.besideCaller = true; invocation.newColumnBeside = target == nil; invocation.besideTakesFocus = true
        openInPane(folder: folder, in: pane, link: link, machine: machine, focus: false, created: AgentBesidePlacement.placed(invocation, in: pane, then: nil))
    }

    @discardableResult
    func openDropped(folder: URL, in pane: PaneController, placed: (@MainActor (SurfaceID) -> Void)?) -> Bool {
        openInPane(folder: folder.standardizedFileURL, in: pane, link: services?.agentGit.local, machine: nil, focus: placed == nil, created: placed, requireStoreTab: placed != nil)
    }

    @discardableResult
    func openInPane(folder: URL, in pane: PaneController, link: AgentPaneGitLink?, machine: DaemonService? = nil, focus: Bool, created: (@MainActor (SurfaceID) -> Void)? = nil, fallbackClose: (@MainActor () -> Void)? = nil, requireStoreTab: Bool = false) -> Bool {
        guard let services else { return false }
        if machine == nil || machine?.isLocal == true { services.viewers.recents.record(folder, as: .folder) }
        let key = LocalPageTab.makeKey(.files)
        tabs[key] = Tab(folder: folder, link: link, machine: self.machine(machine.flatMap { $0.isLocal ? nil : $0.machineID }))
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

    func makePage(folder: URL?, machine: MachineFileTree?, link: AgentPaneGitLink?,
                  initialFile: String? = nil, key: String, onFolderChanged: @escaping @MainActor (URL) -> Void,
                  onOpen: @escaping @MainActor (URL) async -> String?) -> PageWebView? {
        guard let services else { return nil }
        weak var weakPage: PageWebView?
        var chooseFolder: (@MainActor (URL?) async -> URL?)?, recentFolders: (@MainActor () async -> [FileTreeRecentFolder])?
        var folderChanged: (@MainActor (URL) -> Void)?, startDrag: (@MainActor (URL) async -> Bool)?
        if machine == nil {
            chooseFolder = { @MainActor [weak services] (currentParent: URL?) async -> URL? in
                let fallback = services?.viewers.recents.paths(.folder).first.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                return await FileTreePageProvider.pickLocalFolder(startingAt: currentParent ?? fallback, over: weakPage?.window ?? services?.windows.active?.window)
            }
            recentFolders = { @MainActor [weak services] () async -> [FileTreeRecentFolder] in
                guard let services else { return [] }
                return await Self.mergedRecentFolders(services: services)
            }
            folderChanged = { @MainActor [weak services] (next: URL) in
                services?.viewers.recents.record(next, as: .folder); onFolderChanged(next)
                if let pane = services?.paneController(showingTab: key) { pane.apply(pane.snapshot()) }
            }
            startDrag = { @MainActor [weak services] (url: URL) async -> Bool in
                guard let drags = services?.linkDrags else { return false }
                return await withCheckedContinuation { done in
                    if !drags.begin(url, screenPoint: NSEvent.mouseLocation, onEnd: { done.resume(returning: true) }) { done.resume(returning: false) }
                }
            }
        }
        let provider = FileTreePageProvider(folder: folder, onMachine: machine != nil, files: { machine == nil ? LocalFilePageFiles() : machine?.files }, initialFile: initialFile,
                                            noFolderMessage: FileTreeStrings.noFolder, unavailableMessage: FileTreeStrings.unavailable,
                                            listRemote: { machine == nil ? await link?.listFiles(in: $0) : await machine?.list($0) }, reachesThroughLink: { await machine?.reachesThroughLink($0) ?? true }, chooseFolder: chooseFolder,
                                            recentFolders: recentFolders, onFolderChanged: folderChanged, startDrag: startDrag, open: onOpen)
        let native = AppPageNativeProvider(services: services, page: .files)
        guard let page = PageWebView(descriptor: .files, routes: [PageRoute(prefix: "cmux.files.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]) else { return nil }
        weakPage = page; native.anchor = { [weak page] in page }; page.fileDrop = provider.folderDrop { [weak page] in page?.reload() }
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
        guard let page = makePage(folder: tab.folder, machine: tab.machine, link: tab.link, key: key,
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
        guard let daemon = machine.daemon, let opener = services.viewers.fileOpener as? FilePageOpener, await !machine.reachesThroughLink(file.path) else { return FileTreeStrings.unavailable }
        return opener.open(file, on: daemon, in: services.paneController(showingTab: key), userChose: true, noFollow: true)
    }
}
