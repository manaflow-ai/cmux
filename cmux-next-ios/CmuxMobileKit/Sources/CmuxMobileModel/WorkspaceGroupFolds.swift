import Foundation

/// This phone's fold of each workspace group. A group's fold on the phone and its fold in the
/// Mac's sidebar are two views of the same data: collapsing or expanding a group here never
/// changes the Mac, and the Mac's fold never changes the phone's (Aziz, 2026-12-04: "they're
/// independent and are just modes of viewing the same data").
///
/// The classic app's rule (`MobileWorkspaceGroupCollapseStore`): the first time this phone sees a
/// group, it takes the fold the Mac reports and keeps it. After that the fold is whatever this
/// phone last chose. The map is keyed by Mac and group id, and it survives relaunches.
public final class WorkspaceGroupFolds: @unchecked Sendable {
    private let lock = NSLock()
    private let write: ([String: Bool]) -> Void
    private var map: [String: Bool]

    public init(load: () -> [String: Bool], save: @escaping ([String: Bool]) -> Void) {
        map = load()
        write = save
    }

    /// Backed by `defaults` under `key`.
    public convenience init(defaults: UserDefaults, key: String = "cmuxMobile.workspaceGroupFolds.v1") {
        self.init(
            load: { defaults.dictionary(forKey: key) as? [String: Bool] ?? [:] },
            save: { defaults.set($0, forKey: key) }
        )
    }

    /// The app's store: survives relaunches.
    public static let standard = WorkspaceGroupFolds(defaults: .standard)

    /// A fresh store that forgets everything at deinit (tests, previews, demos).
    public static func inMemory(_ initial: [String: Bool] = [:]) -> WorkspaceGroupFolds {
        WorkspaceGroupFolds(load: { initial }, save: { _ in })
    }

    static func key(macID: String, groupID: String) -> String { "\(macID)/\(groupID)" }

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
            write(map)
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
            var learned = false
            for index in rows.indices {
                guard let group = rows[index].group, !group.id.hasPrefix("pending-") else { continue }
                let key = Self.key(macID: rows[index].macID, groupID: group.id)
                guard let local = map[key] else {
                    map[key] = group.isCollapsed
                    learned = true
                    continue
                }
                if group.isCollapsed != local {
                    rows[index].group?.isCollapsed = local
                    changed = true
                }
            }
            if learned { write(map) }
            return changed
        }
    }
}
