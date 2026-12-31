import CmuxNextCompat
import Darwin
public import Foundation

/// The agent-home folders (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE): a workspace without a folder (the
/// default Home workspace) gives its new agent chats `<base>/<workspace-id>`, where `base` is
/// `~/Library/Application Support/cmux-next/agent-home`. It is the chat cwd and the workspace's only
/// root, made with mode 0700 on first use and marked as made by cmux (``marker``), so acpmux trusts
/// it by construction. There is never a fallback to the home folder: a base
/// that is not canonical, a workspace id that is not safe, or a symlink anywhere in the path gives
/// no folder, and the relay refuses the chat (`transport.path_invalid`).
///
/// A close never deletes a folder (chat files may be in it). The daemon owns closed history, so
/// it moves a closed workspace's folder to the reopened workspace's id on Reopen Closed, and
/// moves a deleted closed workspace's folder into `<base>/.trash-pending`; the app sends that to
/// the Trash (``emptyTrashPending(using:)``), never a hard delete. Everything here touches the
/// disk: call it off the main thread.
public nonisolated struct AgentHome: Sendable, Equatable {
    /// The canonical folder that holds every workspace's folder.
    public let base: String

    public init(base: String) {
        self.base = base
    }

    /// `~/Library/Application Support/cmux-next/agent-home`, a DEV build's own folder in a DEV build
    /// (``BuildStatePaths/agentHome``).
    public static var standard: AgentHome? {
        AgentHome(base: anchored(BuildStatePaths.current.agentHome.path))
    }

    /// The folders a base is built under that the account itself names (HOME, a state root), not
    /// cmux: one of them may be spelled through a symlink (a walk's `HOME=/tmp/...` is
    /// `/private/tmp/...` on disk; a home folder on a linked volume), and the base keeps that
    /// spelling, so ``ensure(_:)`` found a symlink in every path and gave no folder: every new chat
    /// in a folderless workspace was refused with `transport.path_invalid` (feature-flows
    /// agent-chat and customize-composer, 2026-11-29). Only that prefix is resolved; a symlink
    /// at or under the cmux-made folders still gives no folder.
    static var anchors: [String] {
        [NextSupport.currentStateRoot?.path, NSHomeDirectory()].compactMap { $0 }
    }

    /// `base` with its leading anchor (``anchors``) in canonical form, else as given.
    static func anchored(_ base: String, anchors: [String] = AgentHome.anchors) -> String {
        for anchor in anchors {
            // The anchor as typed and standardized: standardizingPath drops a leading /private only when the
            // result exists, so a base under /private/var (not made yet) still reads /private (d37163d4).
            let typed = anchor.count > 1 && anchor.hasSuffix("/") ? String(anchor.dropLast()) : anchor
            for root in [typed, (anchor as NSString).standardizingPath] {
                guard root.hasPrefix("/"), root != "/", base == root || base.hasPrefix(root + "/"),
                      let canonical = AcpmuxPathPolicy.stableCanonical(root) else { continue }
                return canonical + base.dropFirst(root.count)
            }
        }
        return base
    }

    /// A workspace id that names a folder: 1 to 128 characters of `[A-Za-z0-9_-]` (the app's
    /// workspace keys are lowercased UUIDs, the store's home workspace is `home`).
    public static func isSafeID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x5F
        }
    }

    /// `path` in canonical form when it names an existing folder (a "Choose Folder…" pick), else
    /// nil. Touches the disk.
    public static func canonicalFolder(_ path: String) -> String? {
        guard let canonical = AcpmuxPathPolicy.canonical(path), AcpmuxPathPolicy.isDirectory(canonical) else { return nil }
        return canonical
    }

    /// `path` in canonical form (``AcpmuxPathPolicy/canonical(_:)``: realpath, the filesystem's
    /// spelling, NFC) when it exists, else nil, for callers outside this module. Touches the disk.
    public static func canonical(_ path: String) -> String? {
        AcpmuxPathPolicy.canonical(path)
    }

    /// Whether `path` is `/`, the home folder `home` or a folder above it (by path components,
    /// after `~` and `..` are resolved as text). Such a folder is never a chat's implicit folder.
    public static func isHomeOrAbove(_ path: String, home: String? = NSHomeDirectory()) -> Bool {
        let standard = (path as NSString).standardizingPath
        guard standard != "/" else { return true }
        guard let home = home.map({ ($0 as NSString).standardizingPath }) else { return false }
        return AcpmuxPathPolicy.contains(root: standard, path: home)
    }

    /// Whether `path` is the base, a workspace's folder or a folder inside one (by path components,
    /// after `.` and `..` are resolved as text). Does not touch the disk.
    public func contains(_ path: String) -> Bool {
        let standard = (path as NSString).standardizingPath
        return standard.hasPrefix("/") && AcpmuxPathPolicy.contains(root: base, path: standard)
    }

    /// The folder of workspace `id`, nil for an id that is not safe. Does not touch the disk.
    public func path(for id: String) -> String? {
        guard Self.isSafeID(id) else { return nil }
        return base + "/" + id
    }

    /// The canonical folder of workspace `id`, made (mode 0700, owned by this user) when missing.
    /// Nil when the id is not safe, the base is not absolute and canonical, a component of the path
    /// is a symlink or not a folder, or the folder belongs to another user.
    public func ensure(_ id: String) -> String? {
        try? made(id).get()
    }

    /// Why ``ensure(_:)`` made no folder: the rule that broke, with the path it broke at.
    public nonisolated struct Unmade: Error, Equatable, Sendable {
        public var why: String
    }

    /// ``ensure(_:)`` that names the rule a refusal broke, for the start refusal's detail
    /// (feature-flows walk 46310643925: a Customize chat at launch read "path.agent_home_unmade"
    /// and nothing else, so nobody could tell which rule refused it).
    public func made(_ id: String) -> Result<String, Unmade> {
        guard let path = path(for: id) else { return .failure(Unmade(why: "workspace id \"\(id.prefix(140))\" names no safe folder")) }
        if let why = Self.privateFoldersRefusal(path, from: base) { return .failure(Unmade(why: why)) }
        // Every component is checked: the filesystem's own spelling must be the path itself.
        let canonical = AcpmuxPathPolicy.canonical(path)
        guard canonical == path else { return .failure(Unmade(why: "\(path) is spelled \(canonical ?? "(unresolved)") on disk")) }
        Self.mark(path)
        return .success(path)
    }

    /// The file acpmux reads to trust this folder by construction (`trust.rs`, `made_by_cmux`):
    /// the app made it, so nobody is asked about it.
    public static let marker = ".cmux-agent-home"

    /// Writes ``marker`` in `folder` when it is missing (never through a symlink). A folder that
    /// cannot take it still works; acpmux then asks about it as about any folder.
    static func mark(_ folder: String) {
        let path = folder + "/" + marker
        var info = stat()
        if lstat(path, &info) == 0 { return }
        let file = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if file >= 0 { close(file) }
    }

    /// Moves workspace `old`'s folder to workspace `new` (a History reopen): one rename that never
    /// replaces an existing folder. False when either id is not safe, the source is missing, a
    /// symlink or not a folder, or the target exists.
    public func move(from old: String, to new: String) -> Bool {
        guard old != new, let source = path(for: old), let target = path(for: new),
              AcpmuxPathPolicy.canonical(base) == base, Self.isRealFolder(source) else { return false }
        return renamex_np(source, target, UInt32(RENAME_EXCL)) == 0
    }

    /// Sends workspace `id`'s folder to the Trash with `trash` (`FileManager.trashItem`): never a
    /// hard delete. False when there is nothing to trash or the path is a symlink.
    public func trash(_ id: String, using trash: (URL) throws -> Void) -> Bool {
        guard let path = path(for: id), AcpmuxPathPolicy.canonical(base) == base, Self.isRealFolder(path) else { return false }
        do {
            try trash(URL(fileURLWithPath: path, isDirectory: true))
            return true
        } catch {
            return false
        }
    }

    /// `<base>/.trash-pending`, where the daemon puts the folders of deleted closed workspaces.
    public static let trashPending = ".trash-pending"

    /// Sends every folder the daemon left in ``trashPending`` to the Trash with `trash`
    /// (`FileManager.trashItem`). A symlink or a file there is left alone. Returns how many went.
    @discardableResult
    public func emptyTrashPending(using trash: (URL) throws -> Void) -> Int {
        guard AcpmuxPathPolicy.canonical(base) == base else { return 0 }
        let pending = base + "/" + Self.trashPending
        guard Self.isRealFolder(pending), let names = try? FileManager.default.contentsOfDirectory(atPath: pending) else { return 0 }
        var trashed = 0
        for name in names where !name.contains("/") && name != "." && name != ".." {
            let path = pending + "/" + name
            guard Self.isRealFolder(path) else { continue }
            if (try? trash(URL(fileURLWithPath: path, isDirectory: true))) != nil { trashed += 1 }
        }
        return trashed
    }

    /// ``standard``'s ``emptyTrashPending(using:)`` with `FileManager.trashItem`, off the main
    /// thread (at launch and after each closed-history delete).
    public static func emptyStandardTrashPendingInBackground() {
        // task-owner: one sweep of the trash-pending folder; nothing waits for it
        Task.detached(priority: .utility) {
            // ``standard`` itself reads the disk the first time (its anchors), so it is read here too.
            standard?.emptyTrashPending { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
        }
    }

    /// Reads the account's folders (``AccountFolders``: the home folder, ``anchors``, the home folder's
    /// sensitive folders) off the main thread, at launch: after it, ``standard``,
    /// ``AgentPanePrimaryRoot/resolve()`` and a chat's roots read no disk on the main actor
    /// (https://github.com/manaflow-ai/cmux/issues/79960).
    public static func warmInBackground() {
        // task-owner: one read of a few folders at launch; nothing waits for it
        Task.detached(priority: .userInitiated) { _ = AccountFolders.current }
    }

    /// Whether `path` is a folder itself (lstat: a symlink is not), owned by this user.
    static func isRealFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
    }

    /// Walks `path` from `/`: an existing component must be a real folder (never a symlink); the
    /// missing ones at or under `base` are made with mode 0700. The last one is made private again
    /// when its mode is looser. False on the first component that breaks a rule.
    static func makePrivateFolders(_ path: String, from base: String) -> Bool {
        privateFoldersRefusal(path, from: base) == nil
    }

    /// The depth (1 for `/a`) of the first folder of `base` cmux may make: the base's parent, or
    /// `cmux-next` when the base is a build's own `cmux-next/builds/<key>/agent-home`
    /// (``BuildStatePaths/ownRoot``), which nothing else has made on a fresh home.
    private static func firstMadeDepth(_ base: String) -> Int {
        let parts = base.split(separator: "/")
        let ownRoot = parts.count >= 4 && parts[parts.count - 3] == "builds"
            && String(parts[parts.count - 4]) == BuildStatePaths.nextFolder
        return parts.count - (ownRoot ? 3 : 1)
    }

    /// ``makePrivateFolders(_:from:)``'s walk: nil when `path` is a private folder now, else the rule
    /// that broke and the component it broke at.
    static func privateFoldersRefusal(_ path: String, from base: String) -> String? {
        guard base.hasPrefix("/") else { return "base \(base) is not absolute" }
        guard path.hasPrefix(base + "/") else { return "\(path) is not inside base \(base)" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return "\(path) has an empty, . or .. component" }
        let firstMade = firstMadeDepth(base)
        var current = ""
        for (index, part) in parts.enumerated() {
            current += "/" + part
            var info = stat()
            if lstat(current, &info) != 0 {
                let missing = errno
                guard missing == ENOENT else { return "\(current): lstat errno \(missing)" }
                // Only cmux's own folders and the workspace folder may be made here.
                guard index + 1 >= firstMade else { return "\(current) is missing, above the folders cmux makes" }
                if mkdir(current, 0o700) != 0, errno != EEXIST { return "\(current): mkdir errno \(errno)" }
                guard lstat(current, &info) == 0 else { return "\(current): lstat after mkdir errno \(errno)" }
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFLNK: return "\(current) is a symlink"
            default: return "\(current) is not a folder"
            }
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return "\(path): lstat errno \(errno)" }
        guard info.st_uid == getuid() else { return "\(path) belongs to uid \(info.st_uid), not \(getuid())" }
        if info.st_mode & 0o077 != 0, chmod(path, 0o700) != 0 { return "\(path): chmod 0700 errno \(errno)" }
        return nil
    }
}

/// The agent-home folder one pane's new chats get when its workspace has no folder.
public nonisolated struct AgentHomeFill: Sendable, Equatable {
    public var home: AgentHome
    public var workspace: String

    public init(home: AgentHome, workspace: String) {
        self.home = home
        self.workspace = workspace
    }

    /// The folder id of a page no workspace holds (``unheld(in:)``). Never a workspace key: those
    /// are lowercased UUIDs and `home`.
    public static let unheldID = "no-workspace"

    /// The agent-home fill of a page no tab store wired (a prewarmed New Tab spare, parked before
    /// any tab adopts it): `<base>/no-workspace`. Such a page still starts the hidden Cloud
    /// sessions its New Tab context reads (GitHub picker, Cloud catalog, Cloud machines, Cloud
    /// prewarm: `session/new` with `noProject`). With no workspace there was no folder to fill and
    /// the relay refused each one with `path.no_start_folder` (Leo's NIGHTLY, 2026-12-05 and 06: dozens
    /// per launch, which the nightly updater counted as a broken build). Nil when `home` is nil.
    public static func unheld(in home: AgentHome?) -> AgentHomeFill? {
        home.map { AgentHomeFill(home: $0, workspace: unheldID) }
    }
}
