import CmuxNextCompat
public import CmuxNextControl
public import Foundation

/// One helper the person added: the code cmux shows in a pane (PROTOCOL.md, "Which helpers cmux shows").
public nonisolated struct RemoteLayerAddedHelper: Codable, Sendable, Equatable, Identifiable {
    /// A developer's helper: `TEAM.identifier`. One built on this Mac: `local:` and its path.
    public var id: String
    public var name: String
    /// Where it was added from.
    public var path: String
    public var identifier: String
    /// The developer team; nil for a helper built on this Mac.
    public var teamID: String?
    /// The one build cmux shows of a helper built on this Mac (`reload` moves it to a rebuild); nil for a developer's
    /// helper, whose every build signed by the same team shows.
    public var cdhash: String?
    /// That build's code for each architecture, when it came from a universal file (the kernel runs one of them).
    public var cdhashes: [String]?
    public var addedAt: Date
    /// What the person let it use of cmux itself (``ControlHelperAccess``); nil for nothing, as every helper added
    /// before levels existed. Only their click on cmux's card sets or raises it; lowering it asks nothing.
    public var access: ControlHelperAccess?
    /// The person let it take cmux's shortcuts while its pane has the keyboard (``RemoteLayerPaneShortcuts``): only their
    /// click on the card sets it, and a new entry for the helper (other code they add or use) starts without it. Nil: no.
    public var takesShortcuts: Bool?
    /// nil follows the helper's signed Info.plist, including pre-v2 entries.
    public var openAtLaunch: Bool?

    public init(signer: RemoteLayerHelperSigner, name: String, addedAt: Date = Date(), access: ControlHelperAccess? = nil) {
        self.access = access
        id = signer.teamID.map { "\($0).\(signer.identifier)" } ?? "local:\(signer.path)"
        self.name = name
        path = signer.path
        identifier = signer.identifier
        teamID = signer.teamID
        cdhash = signer.builtHere ? signer.cdhash : nil
        cdhashes = signer.builtHere ? signer.cdhashes : nil
        self.addedAt = addedAt
    }

    /// The code requirement the helper's code must satisfy: the team's certificate from Apple and the identifier, or
    /// for a helper built on this Mac, the identifier and the one build.
    var requirement: String {
        if let teamID { return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamID)\"" }
        let any = builds.map { "cdhash H\"\($0)\"" }.joined(separator: " or ")
        return "identifier \"\(identifier)\" and (\(any.isEmpty ? "cdhash H\"\"" : any))"
    }

    /// The builds cmux shows of a helper built on this Mac: each architecture's (an entry from before cmux kept them:
    /// its one build).
    var builds: [String] { cdhashes ?? cdhash.map { [$0] } ?? [] }

    /// Whether `signer` is this helper's code, by what it claims (the requirement then confirms it).
    func covers(_ signer: RemoteLayerHelperSigner) -> Bool {
        guard signer.identifier == identifier, signer.teamID == teamID else { return false }
        return teamID != nil || !Set(builds).isDisjoint(with: signer.cdhashes)
    }

    /// Whether `signer` is this helper in other code: the same identifier, from the same team or at the same path.
    func isSameHelper(_ signer: RemoteLayerHelperSigner) -> Bool {
        signer.identifier == identifier && ((teamID != nil && signer.teamID == teamID) || isAt(signer.path))
    }

    /// Whether `other` is the file this helper was added from, through any symbolic link: a file's signature names the
    /// path cmux was given (`/tmp/app`), a running process's the file the kernel opened (`/private/tmp/app`).
    func isAt(_ other: String) -> Bool {
        other == path || RemoteLayerOwnCode.resolved(other) == RemoteLayerOwnCode.resolved(path)
    }
}

/// What cmux does with a helper's code.
public nonisolated enum RemoteLayerHelperVerdict: Equatable, Sendable {
    case added(RemoteLayerAddedHelper)
    case notAdded
    /// A helper the person added, in code that is not what they added (a rebuild, a replaced file).
    case changed(RemoteLayerAddedHelper)
}

/// The helpers the person added, kept where only cmux writes: the app's Keychain (``Storage``), which another
/// program of this user cannot change without macOS asking the person. A list in a file would be one any program
/// could add itself to.
///
/// Reads and writes touch the Keychain, which can take seconds: every call that may is `async` and runs off the
/// main thread, and the list is read once, then kept in memory.
public nonisolated final class RemoteLayerHelperApprovals: Sendable {
    /// Where the list is kept: the app's Keychain item (CmuxNextApp), memory in tests.
    public struct Storage: Sendable {
        public var load: @Sendable () -> Data?
        public var save: @Sendable (Data) -> Void

        public init(load: @escaping @Sendable () -> Data?, save: @escaping @Sendable (Data) -> Void) {
            self.load = load
            self.save = save
        }

        /// A list that lives as long as the process (tests, a build with no Keychain).
        public static func memory() -> Storage {
            let data = Mutex<Data?>(nil)
            return Storage(load: { data.withLock { $0 } }, save: { saved in data.withLock { $0 = saved } })
        }
    }

    private let storage: Storage
    /// Nil until first read.
    private let entries = Mutex<[RemoteLayerAddedHelper]?>(nil)
    /// Saves, in order, off every caller's thread.
    private let writes = DispatchQueue(label: "cmux.remote-layer.approvals", qos: .utility)

    public init(storage: Storage) {
        self.storage = storage
    }

    /// Every helper the person added.
    @concurrent public func all() async -> [RemoteLayerAddedHelper] { loaded() }

    /// What cmux does with `code`. Off the main thread: it may read the Keychain, and checks the code's signature.
    func verdict(for code: RemoteLayerCode) -> RemoteLayerHelperVerdict {
        let list = loaded()
        if let entry = list.first(where: { $0.covers(code.signer) && code.satisfies($0.requirement) }) { return .added(entry) }
        if let entry = list.first(where: { $0.isSameHelper(code.signer) }) { return .changed(entry) }
        return .notAdded
    }

    /// Adds `signer` (the person said Add), in place of an entry for the same helper.
    @concurrent @discardableResult
    public func add(_ signer: RemoteLayerHelperSigner, name: String, access: ControlHelperAccess? = nil) async -> RemoteLayerAddedHelper {
        var entry = RemoteLayerAddedHelper(signer: signer, name: name, access: access)
        change { list in
            entry.openAtLaunch = list.first { $0.id == entry.id }?.openAtLaunch
            list.removeAll { $0.id == entry.id || $0.isSameHelper(signer) }
            list.append(entry)
        }
        return entry
    }

    /// Removes the helper named by its id, name or path; the one removed, nil when none matched.
    @concurrent public func remove(_ query: String) async -> RemoteLayerAddedHelper? {
        guard let entry = Self.find(query, in: loaded()) else { return nil }
        change { $0.removeAll { $0.id == entry.id } }
        return entry
    }

    /// A helper built on this Mac, rebuilt at the path it was added from: cmux shows the new build from now on (the
    /// caller checked who asks). The entry moved, nil when `signer` is no rebuild of an added helper.
    @concurrent public func retrust(_ signer: RemoteLayerHelperSigner) async -> RemoteLayerAddedHelper? {
        guard signer.builtHere, var entry = loaded().first(where: { $0.teamID == nil && $0.identifier == signer.identifier && $0.isAt(signer.path) })
        else { return nil }
        entry.cdhash = signer.cdhash
        entry.cdhashes = signer.cdhashes
        entry.takesShortcuts = nil  // the person's word was for the build they had then
        change { list in list = list.map { $0.id == entry.id ? entry : $0 } }
        return entry
    }

    /// Sets what the helper `query` names may use of cmux (nil: nothing); the entry after, nil when none matched.
    /// SECURITY: the caller decides who may: raising a level takes the person's click on the card
    /// (``RemoteLayerPanes/setAccess(_:to:requester:)``).
    @concurrent @discardableResult public func setAccess(_ query: String, to access: ControlHelperAccess?) async -> RemoteLayerAddedHelper? {
        guard var entry = Self.find(query, in: loaded()) else { return nil }
        entry.access = access
        change { list in list = list.map { $0.id == entry.id ? entry : $0 } }
        return entry
    }

    /// Keeps the person's word on whether the added helper with `id` takes cmux's shortcuts (their click on the card, or
    /// its taking back); the entry as kept, nil when none has that id. `asked`: the entry the card was about; their
    /// Allow counts only while the entry is still that code (not removed, or moved to another build, since).
    @concurrent @discardableResult
    public func setTakesShortcuts(_ takes: Bool, id: String, asked: RemoteLayerAddedHelper? = nil) async -> RemoteLayerAddedHelper? {
        var kept: RemoteLayerAddedHelper?
        change { list in
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            if let asked, list[index].teamID != asked.teamID || list[index].builds != asked.builds { return }
            list[index].takesShortcuts = takes ? true : nil
            kept = list[index]
        }
        return kept
    }

    /// Whether the person's word lets `helper`, as a pane's launch read it, take cmux's shortcuts now: the list as it is
    /// in memory (a launch has read it), never the Keychain, so the key router asks on each key. The entry must still be
    /// that code's: one removed, or added again in other code, lets nothing through.
    public func letsTakeShortcuts(_ helper: RemoteLayerAddedHelper) -> Bool {
        entries.withLock { list in
            list?.contains { $0.id == helper.id && $0.teamID == helper.teamID && $0.builds == helper.builds && $0.takesShortcuts == true } ?? false
        }
    }

    @concurrent func setOpenAtLaunch(_ id: String, to enabled: Bool) async {
        change { entries in
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[index].openAtLaunch = enabled
        }
    }

    /// The entry `query` names: its id, path or name (case-insensitive), in that order.
    static func find(_ query: String, in list: [RemoteLayerAddedHelper]) -> RemoteLayerAddedHelper? {
        let path = (query as NSString).expandingTildeInPath
        return list.first { $0.id == query } ?? list.first { $0.path == path }
            ?? list.first { $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame }
    }

    /// Returns once every save asked for so far is done (tests).
    func waitForSaves() { writes.blockingSync {} }

    private func loaded() -> [RemoteLayerAddedHelper] {
        if let cached = entries.withLock({ $0 }) { return cached }
        // Read outside the lock: a Keychain read can take seconds, and nothing waits on it.
        let read = storage.load().flatMap { try? JSONDecoder().decode([RemoteLayerAddedHelper].self, from: $0) } ?? []
        return entries.withLock { current in
            if let current { return current }
            current = read
            return read
        }
    }

    private func change(_ body: (inout [RemoteLayerAddedHelper]) -> Void) {
        let base = loaded()
        let data: Data? = entries.withLock { current in
            var list = current ?? base
            body(&list)
            current = list
            return try? JSONEncoder().encode(list)
        }
        guard let data else { return }
        writes.async { [storage] in storage.save(data) }
    }
}
