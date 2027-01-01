package import CmuxNextFiles; package import CmuxNextFilesUI; import CmuxNextOnboarding; package import CmuxNextPages; public import Foundation; import Observation

/// The right sidebar's file explorer (classic's Files mode): a folder tree
/// rooted at the focused terminal's folder, folders first, hidden items left
/// out, with one selected row, each row with its git state. Listing runs off
/// the main actor through the injected ``DirectoryListing`` and git through
/// the injected runner, so tests drive it against a temp folder and a fake git.
/// A file-system watch on the root and its repository's `.git` folder
/// (``FileTreeWatching``) lists the tree again after a change made outside cmux.
@MainActor
@Observable
public final class FileExplorerModel {
    /// The folder the tree shows; nil before the first ``setRoot(_:)``.
    public private(set) var root: URL?
    /// The visible rows, in display order.
    package private(set) var rows: [FileExplorerRow] = []
    /// The selected row's item.
    public var selection: URL?
    /// The root could not be read (the system's message); nil while it lists.
    public private(set) var failure: String?
    /// The root is in a privacy-protected folder the person has not asked to see this session
    /// (LAUNCH-NO-TCC-PROMPTS): nothing is listed or watched there until ``setRoot(_:asked:)``
    /// with `asked`, the section's Show Contents button.
    public private(set) var held = false

    @ObservationIgnored private let lister: any DirectoryListing
    @ObservationIgnored private let git: any MarkdownGitRunning
    @ObservationIgnored private var children: [URL: [FileEntry]] = [:]
    /// Git states by the item's absolute path (symlinks resolved, as git prints them).
    @ObservationIgnored private var gitStates: [String: FileGitState] = [:]
    /// Folders (absolute, resolved) with a changed item inside.
    @ObservationIgnored private var changedFolders: Set<String> = []
    /// The root with symlinks resolved, the prefix git's paths share.
    @ObservationIgnored private var resolvedRoot = ""
    @ObservationIgnored private var expanded: Set<URL> = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let watcher: any FileTreeWatching
    /// The folders the running watch covers, and its task.
    @ObservationIgnored private var watched: [URL] = []
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// Whether a folder is privacy-protected (``inProtectedFolder(_:)``; a fake in tests).
    @ObservationIgnored private let isProtected: @MainActor (URL) -> Bool
    /// Protected folders the person asked to see: these and the folders inside them list.
    @ObservationIgnored private var asked: Set<URL> = []

    /// - Parameter isProtected: Whether a folder is privacy-protected; by default the one
    ///   protected-folder list, by the folder's spelling.
    package init(lister: any DirectoryListing = DirectoryLister(), git: any MarkdownGitRunning = ProcessMarkdownGitRunner(),
         watcher: any FileTreeWatching = FileTreeWatcher(), isProtected: @escaping @MainActor (URL) -> Bool = { FileExplorerModel.inProtectedFolder($0) }) {
        self.lister = lister; self.git = git; self.watcher = watcher; self.isProtected = isProtected
    }
    /// Whether `folder` is in a privacy-protected folder (~/Downloads, ~/Desktop, iCloud Drive,
    /// another volume), by its spelling: resolving it would read inside.
    public nonisolated static func inProtectedFolder(_ folder: URL) -> Bool { PrivacyFolder.containing(folder.standardizedFileURL.path, homePath: NSHomeDirectory()) != nil }
    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    // Each handle here is Sendable and stops from any thread: a release off main cleans up too.
    nonisolated deinit { watching?.cancel() }

    /// Watches `folders` (the root, and the repository's `.git` folder): each burst of changes
    /// lists the tree again. The same folders keep the running watch.
    private func watch(_ folders: [URL]) {
        guard folders != watched else { return }
        watched = folders; watching?.cancel()
        let changes = watcher.changes(under: folders)
        watching = Task { [weak self] in for await _ in changes { guard let self else { return }; await self.reload() } }
    }

    /// Shows the tree of `folder`; the same folder only re-reads it. A privacy-protected folder
    /// the person has not asked for is held (``held``): it is not read.
    /// - Parameter asked: The person asked to see this folder (Show Contents).
    public func setRoot(_ folder: URL, asked: Bool = false) async {
        let folder = folder.standardizedFileURL
        if folder != root { root = folder; children = [:]; expanded = []; selection = nil }
        if asked { self.asked.insert(folder) }
        guard !isProtected(folder) || self.asked.contains(where: { folder == $0 || folder.path.hasPrefix($0.path + "/") }) else {
            held = true; generation += 1; failure = nil; children = [:]; rows = []
            watching?.cancel(); watching = nil; watched = []; return
        }
        held = false; await reload()
    }

    /// Lists the root and every expanded folder again (the folder may have changed since).
    public func reload() async {
        guard let root, !held else { return }
        generation += 1; let mine = generation; var listed: [URL: [FileEntry]] = [:]
        do { listed[root] = try await lister.list(root) } catch {
            guard mine == generation else { return }
            failure = error.localizedDescription; children = [:]; rows = []; return
        }
        for folder in expanded { listed[folder] = (try? await lister.list(folder)) ?? [] }
        let status = await readGit(root)
        guard mine == generation else { return }
        failure = nil; children = listed; (resolvedRoot, gitStates, changedFolders) = (status.root, status.states, status.folders); rebuild()
        watch([root] + (status.top.map { [URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(".git", isDirectory: true)] } ?? []))
    }

    /// Expands `folder` when it is collapsed (a new item goes inside it).
    public func expand(_ folder: URL) async { if !expanded.contains(folder) { await toggle(folder) } }

    /// `git status` of the repository holding `root` (read-only, no optional locks): nothing outside one.
    private func readGit(_ root: URL) async -> (root: String, states: [String: FileGitState], folders: Set<String>, top: String?) {
        let resolved = root.resolvingSymlinksInPath().path
        guard let top = await git.run(["rev-parse", "--show-toplevel"], in: root.path), top.status == 0 else { return (resolved, [:], [], nil) }
        let topPath = URL(fileURLWithPath: top.output.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
        guard !topPath.isEmpty, let output = await git.run(FileGitState.statusArguments(top: topPath), in: topPath), output.status == 0 else { return (resolved, [:], [], nil) }
        let indexed = Self.buildGitIndex(topPath: topPath, parsed: FileGitState.parse(output.output)); return (resolved, indexed.states, indexed.folders, topPath)
    }

    package nonisolated static func buildGitIndex(topPath: String, parsed: [String: FileGitState]) -> (states: [String: FileGitState], folders: Set<String>) {
        guard !parsed.isEmpty else { return ([:], []) }
        var states = [String: FileGitState](minimumCapacity: parsed.count), folders = Set<String>()
        let topPrefix = topPath == "/" ? "/" : (topPath.hasSuffix("/") ? topPath : (topPath + "/")), topCount = topPath.count
        for (relative, state) in parsed {
            let path = joinPathFast(base: topPath, prefix: topPrefix, relative: relative)
            states[path] = state
            var parent = parentDirFast(path)
            while parent.count > topCount, folders.insert(parent).inserted { parent = parentDirFast(parent) }
        }
        return (states, folders)
    }

    private nonisolated static func joinPathFast(base: String, prefix: String, relative: String) -> String {
        var copy = relative
        let simple = copy.withUTF8 { b -> Bool in
            guard b.count > 0, b[0] != 0x2F, b[b.count &- 1] != 0x2F else { return false }
            var prev = false
            for x in b { if x == 0x2F { if prev { return false }; prev = true } else { prev = false } }
            return true
        }
        return simple ? (prefix + relative) : (base as NSString).appendingPathComponent(relative)
    }

    private nonisolated static func parentDirFast(_ path: String) -> String {
        var copy = path
        let fast: String? = copy.withUTF8 { b in
            let n = b.count; guard n > 1 else { return n == 1 && b[0] == 0x2F ? "/" : "" }
            if b[n &- 1] == 0x2F { return nil }
            var i = n &- 1; while i >= 0 && b[i] != 0x2F { i &-= 1 }
            if i < 0 { return "" }; if i == 0 { return "/" }; if b[i &- 1] == 0x2F { return nil }
            return String(decoding: UnsafeBufferPointer(rebasing: b[0..<i]), as: UTF8.self)
        }
        return fast ?? (path as NSString).deletingLastPathComponent
    }

    /// The git state of the item at `url` (under the root).
    private func gitState(of url: URL, isFolder: Bool, rootBase: String, resolvedPrefix: String) -> FileGitState? {
        if gitStates.isEmpty && changedFolders.isEmpty { return nil }
        let u = url.path, rel = u.hasPrefix(rootBase) ? String(u.dropFirst(rootBase.count)) : u
        let path = Self.joinPathFast(base: resolvedRoot, prefix: resolvedPrefix, relative: rel)
        return gitStates[path] ?? (isFolder && changedFolders.contains(path) ? .containsChanges : nil)
    }

    /// Expands a collapsed folder (listing it) or collapses an expanded one.
    public func toggle(_ folder: URL) async {
        if expanded.remove(folder) != nil { rebuild(); return }
        let entries = (try? await lister.list(folder)) ?? []
        expanded.insert(folder); children[folder] = entries; rebuild()
    }

    /// The row of `url`, if it shows.
    package func row(_ url: URL) -> FileExplorerRow? { rows.first { $0.url == url } }

    /// The selected row, if it still shows.
    package var selectedRow: FileExplorerRow? { selection.flatMap(row) }

    /// `url`'s path under the root ("Sources/App.swift"); the full path outside it.
    public func relativePath(of url: URL) -> String {
        guard let root else { return url.path }
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"; return url.path.hasPrefix(base) ? String(url.path.dropFirst(base.count)) : url.path
    }

    private func rebuild() {
        guard let root else { rows = []; return }
        let rootPath = root.path, rootBase = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        let resolvedPrefix = resolvedRoot == "/" ? "/" : (resolvedRoot.hasSuffix("/") ? resolvedRoot : (resolvedRoot + "/"))
        var out: [FileExplorerRow] = []; out.reserveCapacity(rows.count)
        func add(_ folder: URL, depth: Int) {
            for entry in Self.sorted(children[folder] ?? []) {
                let url = entry.url.standardizedFileURL, isFolder = entry.kind == .folder, open = isFolder && expanded.contains(url)
                out.append(FileExplorerRow(url: url, name: entry.name, depth: depth, isFolder: isFolder, isExpanded: open,
                                           git: gitState(of: url, isFolder: isFolder, rootBase: rootBase, resolvedPrefix: resolvedPrefix)))
                if open { add(url, depth: depth + 1) }
            }
        }
        add(root, depth: 0); rows = out
    }

    /// Folders first, then by name as Finder sorts; hidden items left out.
    private static func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        var visible: [FileEntry] = []; visible.reserveCapacity(entries.count)
        for e in entries where !e.isHidden { visible.append(e) }
        visible.sort { ($0.kind == .folder) != ($1.kind == .folder) ? ($0.kind == .folder) : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return visible
    }
}
