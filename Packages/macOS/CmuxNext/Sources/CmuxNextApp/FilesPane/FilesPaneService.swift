import AppKit
import CmuxNextActions
import CmuxNextFiles
import CmuxNextIcons
import CmuxNextPages

extension InternalPageID {
    /// Standalone Files tabs (`files.open`, `palette.openFilesPane`, Reveal in cmux Files).
    nonisolated static let filesPane = InternalPageID(rawValue: "files-pane")
}

/// Owns standalone Files tabs (`files.open`, `palette.openFilesPane`, Home folder open, and Reveal),
/// rendering each tab with the web Files page (`cmux-page://cmux.files/`) backed by ``FileTreePageProvider``.
@MainActor
final class FilesPaneService: InternalPageProvider {
    private struct Tab {
        var folder: URL
        var initialFile: String?
        var page: PageWebView?
    }

    private weak var services: AppServices?
    private var tabs: [String: Tab] = [:]
    /// Shared directory lister kept for ``FileExplorerService``.
    let directoryLister = DirectoryLister(outOfProcess: .forThisBuild())
    /// The folder the next new tab opens on (``open(folder:focus:)``); active pane folder or home when nil.
    private var pendingFolder: URL?
    /// The item the next new tab opens immediately (``reveal(_:focus:)``).
    private var pendingSelection: URL?

    init(services: AppServices) {
        self.services = services
    }

    var page: InternalPageID { .filesPane }
    var title: String { FileTreeStrings.title }
    var symbol: String { "folder" }
    var icon: IconName? { .folder }

    func title(for key: String) -> String {
        guard let folder = tabs[key]?.folder else { return title }
        return folder.path == "/" ? "/" : FolderDisplayName().name(of: folder)
    }

    func route(for key: String) -> String? { tabs[key]?.folder.standardizedFileURL.path }

    func restore(_ route: String, for key: String) {
        guard tabs[key] == nil, route.hasPrefix("/") else { return }
        tabs[key] = Tab(folder: URL(fileURLWithPath: route, isDirectory: true).standardizedFileURL)
    }

    /// Opens a new Files tab on `folder` (default: active pane folder or home) after the active
    /// window's focused tab; `focus` false for automation (no focus change).
    func open(folder: URL? = nil, focus: Bool) throws {
        guard let services, let window = services.windows.active else { throw ActionFailure(message: RefusalStrings.noWindowOpen) }
        pendingFolder = (folder ?? defaultFolder(in: window)).standardizedFileURL
        guard services.pages.openNew(.filesPane, in: window, focus: focus) != nil else {
            pendingFolder = nil
            throw ActionFailure(message: RefusalStrings.noWindowOpen)
        }
    }

    /// Opens a new Files tab on `item`'s folder and opens `item` inside it. A folder opens on itself.
    func reveal(_ item: URL, focus: Bool) throws {
        let isFolder = FileOpenKind(url: item) == .folder
        pendingSelection = isFolder ? nil : item
        do {
            try open(folder: isFolder ? item : item.deletingLastPathComponent(), focus: focus)
        } catch {
            pendingSelection = nil
            throw error
        }
    }

    private func defaultFolder(in window: WindowController) -> URL {
        if let services, let focused = services.fileExplorers.folder(focusedIn: window) { return focused }
        if let pane = window.focusedPane, let path = ViewerService.folder(of: pane) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: InternalPageProvider

    func makeView(for key: String, in window: WindowController?) -> NSView {
        guard let services else { return NSView() }
        var tab = tabs[key] ?? Tab(folder: (pendingFolder ?? FileManager.default.homeDirectoryForCurrentUser).standardizedFileURL)
        pendingFolder = nil
        if let selection = pendingSelection {
            pendingSelection = nil
            tab.initialFile = selection.lastPathComponent
        }
        let fileAccess = services.viewers.editorPages.machineFiles(on: nil, noFollow: false)
        let provider = FileTreePageProvider(
            folder: tab.folder,
            onMachine: false,
            files: fileAccess,
            initialFile: tab.initialFile,
            noFolderMessage: FileTreeStrings.noFolder,
            unavailableMessage: FileTreeStrings.unavailable
        ) { [weak self] file in
            guard let self else { return FileTreeStrings.unavailable }
            return self.openFile(file, from: key)
        }
        let native = AppPageNativeProvider(services: services, page: .files)
        let routes = [PageRoute(prefix: "cmux.files.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]
        guard let page = PageWebView(descriptor: .files, routes: routes) else {
            tabs[key] = tab
            return NSView()
        }
        native.anchor = { [weak page] in page }
        tab.page = page
        tabs[key] = tab
        return page
    }

    func tabClosed(_ key: String) {
        tabs.removeValue(forKey: key)?.page?.close()
    }

    private func openFile(_ file: URL, from key: String) -> String? {
        guard let services else { return FileTreeStrings.unavailable }
        return services.viewers.fileOpener.open(file, in: services.paneController(showingTab: key))
    }
}
