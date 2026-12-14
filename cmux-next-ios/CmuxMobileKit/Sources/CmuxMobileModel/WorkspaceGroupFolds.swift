import Foundation

/// This phone's fold of each workspace group. A group's fold on the phone and its fold in the
/// Mac's sidebar are two views of the same data: collapsing or expanding a group here never
/// changes the Mac, and the Mac's fold never changes the phone's (Aziz, 2026-12-04: "they're
/// independent and are just modes of viewing the same data").
///
/// The classic app's rule (`MobileWorkspaceGroupCollapseStore`): the first time this phone sees a
/// group, it takes the fold the Mac reports and keeps it. After that the fold is whatever this
/// phone last chose. The map is keyed by Mac and group id, and it survives relaunches.
///
/// The app keeps a row per group in the workspace memory database (`WorkspaceMemoryDatabase`),
/// read once when the store is made and written a row at a time off the main thread. It was one
/// dictionary in `UserDefaults`, written whole each time the phone saw a group for the first time,
/// and it grows with every group of every Mac (Aziz, 2026-12-07: what grows with the workspace
/// list is never written to the preferences). The map here is what the list reads, so a fold
/// shows at once and never waits on the disk.
public final class WorkspaceGroupFolds: @unchecked Sendable {
    public typealias Fold = (macID: String, groupID: String, collapsed: Bool)

    private let lock = NSLock()
    private let write: ([Fold]) -> Void
    private let forgetAll: () -> Void
    private var map: [String: Bool]

    /// `save`: keeps the folds that changed, a row each.
    public init(load: () -> [String: Bool], save: @escaping ([Fold]) -> Void, forget: @escaping () -> Void = {}) {
        map = load()
        write = save
        forgetAll = forget
    }

    /// The key builds before the database kept the whole map under, in `UserDefaults`.
    public static let olderKey = "cmuxMobile.workspaceGroupFolds.v1"

    /// A DEBUG launch argument: start with no saved folds (UI tests). The launch still keeps its
    /// own taps for the next one.
    public static let freshArgument = "-cmux-mobile-fresh-group-folds"

    /// Backed by `database`. `older`: where an older build kept the map; it is added to the
    /// database where the database has no fold for the group, then removed from there.
    public convenience init(database: WorkspaceMemoryDatabase, olderIn older: UserDefaults? = nil) {
        self.init(
            load: { () -> [String: Bool] in
                if let older, older.object(forKey: Self.olderKey) != nil {
                    let kept = (older.dictionary(forKey: Self.olderKey) as? [String: Bool] ?? [:]).compactMap(Self.fold)
                    if kept.isEmpty || database.addGroupFolds(kept) { older.removeObject(forKey: Self.olderKey) }
                }
                return database.groupFolds()
            },
            save: { database.setGroupFolds($0) },
            forget: { database.forgetGroupFolds() })
    }

    /// The app's store: survives relaunches.
    public static let standard: WorkspaceGroupFolds = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(freshArgument) { WorkspaceMemoryDatabase.standard.forgetGroupFolds() }
        #endif
        return WorkspaceGroupFolds(database: .standard, olderIn: .standard)
    }()

    /// A fresh store that forgets everything at deinit (tests, previews, demos).
    public static func inMemory(_ initial: [String: Bool] = [:]) -> WorkspaceGroupFolds {
        WorkspaceGroupFolds(load: { initial }, save: { _ in })
    }

    /// Every fold goes (the account was deleted: its Macs' groups with it).
    public func forget() {
        lock.withLock {
            map = [:]
            forgetAll()
        }
    }

    static func key(macID: String, groupID: String) -> String { "\(macID)/\(groupID)" }

    /// A key of the older map back into its Mac and group. A Mac id has no "/", a group id may.
    static func fold(_ entry: (key: String, value: Bool)) -> Fold? {
        guard let slash = entry.key.firstIndex(of: "/") else { return nil }
        return (String(entry.key[..<slash]), String(entry.key[entry.key.index(after: slash)...]), entry.value)
    }

    /// This phone's fold of the group, or nil when the phone has not seen it yet.
    public func isCollapsed(macID: String, groupID: String) -> Bool? {
        lock.withLock { map[Self.key(macID: macID, groupID: groupID)] }
    }

    /// Collapse or expand the group on this phone only. Saved at once; nothing goes to the Mac.
    /// Returns whether the phone's fold changed.
    @discardableResult
    public func set(macID: String, groupID: String, collapsed: Bool) -> Bool {
        let key = Self.key(macID: macID, groupID: groupID)
        return lock.withLock {
            guard map[key] != collapsed else { return false }
            map[key] = collapsed
            write([(macID, groupID, collapsed)])
            return true
        }
    }

    /// `group` with this phone's fold, when the phone has one for it.
    func shown(_ group: MacWorkspaceGroup?, on macID: String) -> MacWorkspaceGroup? {
        guard var group, let local = isCollapsed(macID: macID, groupID: group.id) else { return group }
        group.isCollapsed = local
        return group
    }

    /// Gives each row's group this phone's fold in place of the Mac's. A group seen for the first
    /// time keeps the Mac's fold, and the phone remembers it from then on. Returns whether any row
    /// changed. A group the phone is still making (`pending-…`, before the Mac names it) shows
    /// open and is not remembered.
    @discardableResult
    func apply(to rows: inout [Workspace]) -> Bool {
        lock.withLock {
            var changed = false
            var learned: [Fold] = []
            for index in rows.indices {
                guard let group = rows[index].group, !group.id.hasPrefix("pending-") else { continue }
                let key = Self.key(macID: rows[index].macID, groupID: group.id)
                guard let local = map[key] else {
                    map[key] = group.isCollapsed
                    learned.append((rows[index].macID, group.id, group.isCollapsed))
                    continue
                }
                if group.isCollapsed != local {
                    rows[index].group?.isCollapsed = local
                    changed = true
                }
            }
            if !learned.isEmpty { write(learned) }
            return changed
        }
    }
}
