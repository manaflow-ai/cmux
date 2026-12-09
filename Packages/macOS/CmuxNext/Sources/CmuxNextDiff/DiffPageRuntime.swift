public import CmuxNextAgentPane
import CmuxNextSettings
public import CmuxNextDaemonService
public import Foundation
import CmuxNextCompat

/// What every diff tab shares: the per-user session root, the sidecar pool
/// (4 children at once, nil when this build has no bundled sidecar) and the
/// language pack feed. Each tab still gets its own grant from ``prepare``.
public final class DiffPageRuntime {
    let root: URL
    public let sidecar: (any DiffSidecarRunning)?
    public let languages: DiffLanguageFeed
    public let isRemote: Bool
    /// Reads the session host's `git.status` of a folder.
    private let status: @MainActor (String) async throws -> JSONValue
    /// The precomputes' sidecar (DiffPageRuntime+Warm.swift): one child at a time, apart from the
    /// tabs' pool, so a person's open never waits behind one.
    let warmSidecar: (any DiffSidecarRunning)?
    /// The precompute in flight per folder, the folders asked again meanwhile, and the precomputed
    /// diffs by repository root, oldest first in `warmOrder`.
    var warming: [String: Task<Void, Never>] = [:]
    var rewarm: Set<String> = []
    var warmedEntries: [String: DiffWarmEntry] = [:]
    var warmOrder: [String] = []
    nonisolated private static let swept = Mutex(false)
    nonisolated private static let live = Mutex<[ObjectIdentifier: DiffSessionGrant]>([:])

    init(root: URL = DiffSessionRoot.url(), sidecar: (any DiffSidecarRunning)?? = nil,
         configFile: URL = CmuxConfigFile.defaultURL(),
         status: (@MainActor (String) async throws -> JSONValue)? = nil,
         isRemote: Bool = false) {
        self.root = root
        let bundled = sidecar == nil ? DiffSidecarLauncher.bundled(root: root) : nil
        self.sidecar = sidecar ?? bundled.map { DiffSidecarPool(runner: $0) }
        warmSidecar = bundled.map { DiffSidecarPool(runner: $0, limit: 1, queueLimit: 4) } ?? self.sidecar
        languages = DiffLanguageFeed(directory: DiffLanguagePack.directory(configFile: configFile))
        self.status = status ?? { _ in throw DiffTabFailure(title: "", message: DiffPageStrings.notRepository) }
        self.isRemote = isRemote
    }

    /// The runtime of the running app: `git.status` through the agent pane's
    /// git link (its own daemon connection, so a slow read never holds
    /// terminal commands).
    public convenience init(git: AgentPaneGitLink) {
        self.init(sidecar: Self.sidecarArgument(isLocal: git.isLocal), status: { directory in
            let data = try await git.read(.status(cwd: directory))
            return try JSONValue.parse(data)
        }, isRemote: !git.isLocal)
    }

    /// Nil asks the initializer to retain the bundled sidecar; `.some(nil)` explicitly disables
    /// it for a remote daemon. Keeping this distinction in one value prevents local tabs from
    /// becoming unavailable when they use the per-chat runtime.
    static func sidecarArgument(isLocal: Bool) -> (any DiffSidecarRunning)?? {
        isLocal ? nil : .some(nil)
    }

    /// The repository `folder` is in, from the session host's `git.status`;
    /// nil when it is in none (or the session host cannot say).
    public func repository(at folder: URL) async -> DiffRepository? {
        guard let status = try? await status(folder.path) else { return nil }
        return DiffRepository(status: status)
    }

    /// The repository `folder` is in on another machine (#25581), from that machine's session
    /// host through `git`: nil when it is in none; throws when the machine did not answer.
    public static func repository(at folder: URL, git: any DiffGitRunning) async throws(AgentPaneGitFailure) -> DiffRepository? {
        DiffRepository(status: try await git.status(folder.path))
    }

    /// The tab's grant (for `repository`'s root) and config, with `turn` as its
    /// Last turn. Fails with a ``DiffTabFailure`` the page shows.
    public func prepare(repository: DiffRepository, source: DiffOpenSource, turn: DiffTurn? = nil) -> Task<DiffTabReady, any Error> {
        // A diff precomputed when an agent's turn ended there: the tab starts on its open session.
        if let warm = takeWarm(repository, source: source, turn: turn) { return Task { warm } }
        let root = root, available = sidecar != nil || isRemote
        return Task {
            guard available else { throw DiffTabFailure(title: repository.name, message: DiffPageStrings.unavailable) }
            let grant = try await Self.grant(root: root, repository: repository.root)
            if Task.isCancelled {
                await Self.drop(grant)
                throw CancellationError()
            }
            return DiffTabReady(grant: grant, config: DiffPageConfig.make(repository: repository, source: source, token: grant.token, turn: turn),
                                turn: turn)
        }
    }

    /// A tab's grant: of `source` (a chat patch) or `repository`, else of the route it came back on (`restored`), read
    /// again first; or, when nothing can show, why (``DiffTabLost``, the page's empty state says so; #76283).
    public func prepare(tab repository: DiffRepository?, source: DiffOpenSource, turn: DiffTurn?, restored: DiffTabRoute?,
                        patches: DiffChatPatchStore, machineName: (String) -> String) -> (ready: Task<DiffTabReady, any Error>?, lost: DiffTabLost?) {
        if let patch = source.chatPatch { return (prepare(chatPatch: patch), nil) }
        if let lost = DiffTabRoute.lost(restored, shows: repository != nil, machineName: machineName) { return (nil, lost) }
        if let restored, let ready = prepare(restored: restored, repository: repository, patches: patches) { return (ready, nil) }
        return (repository.map { prepare(repository: $0, source: source, turn: turn) }, nil)
    }

    /// The grant of a tab restored on `route` (#76283): its repository or chat patch read again
    /// first. A folder of this Mac that is gone, or a patch whose saved copy is, fails with
    /// ``DiffTabLost`` (the page's empty state says so). Nil for a route with nothing to show.
    func prepare(restored route: DiffTabRoute, repository: DiffRepository?, patches: DiffChatPatchStore) -> Task<DiffTabReady, any Error>? {
        switch route {
        case .chatPatch(let title, let saved?):
            // task-owner: the tab's grant; its provider holds it as `ready` and cancels it on close
            return Task {
                guard let patch = await patches.load(saved) else { throw DiffTabLost(.chatPatch, path: title) }
                return try await self.prepare(chatPatch: patch).value
            }
        case .repository(let root):
            guard let repository else { return nil }
            // task-owner: the tab's grant; its provider holds it as `ready` and cancels it on close
            return Task {
                guard await Self.isFolder(root) else { throw DiffTabLost(.missing, path: root) }
                return try await self.prepare(repository: repository, source: .default).value
            }
        case .machine, .chatPatch:
            return repository.map { prepare(repository: $0, source: .default) }
        }
    }

    @concurrent nonisolated static func isFolder(_ path: String) async -> Bool {
        var directory: ObjCBool = false
        return FileManager.checked.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// The grant and config of a tab that shows only `patch` (``DiffChatPatch``). No
    /// sidecar reads it: the page fetches the patch file the grant lists. The grant's repository is
    /// the session root itself, so its token names no folder of the person's.
    public func prepare(chatPatch patch: DiffChatPatch) -> Task<DiffTabReady, any Error> {
        let root = root
        return Task {
            let grant = try await Self.grant(root: root, repository: root.path)
            if Task.isCancelled {
                await Self.drop(grant)
                throw CancellationError()
            }
            return DiffTabReady(grant: grant, config: DiffPageConfig.chatPatch(title: patch.title, token: grant.token, file: patch.file),
                                turn: nil, chatPatch: patch)
        }
    }

    @concurrent static func grant(root wanted: URL, repository: String) async throws -> DiffSessionGrant {
        let root: URL
        do {
            root = try DiffSessionRoot.prepare(wanted)
        } catch {
            throw DiffTabFailure(title: (repository as NSString).lastPathComponent, message: DiffPageStrings.unavailable)
        }
        let sweep = swept.withLock { swept -> Bool in
            defer { swept = true }
            return !swept
        }
        if sweep { DiffSessionRoot.sweep(root) }
        let grant = try DiffSessionGrant.create(root: root, repository: repository)
        live.withLock { $0[ObjectIdentifier(grant)] = grant }
        return grant
    }

    @concurrent static func drop(_ grant: DiffSessionGrant) async {
        live.withLock { $0[ObjectIdentifier(grant)] = nil }
        grant.remove()
    }

    /// App quit: removes every live grant now, on the calling thread (the
    /// process is ending; nothing else will).
    public static func removeAllGrantsNow() {
        let grants = live.withLock { live -> [DiffSessionGrant] in
            defer { live.removeAll() }
            return Array(live.values)
        }
        for grant in grants { grant.remove() }
    }
}
