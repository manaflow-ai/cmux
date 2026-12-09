import Observation

/// One loaded setting a reader observes alone (``SettingsController/loaded(_:)``).
@MainActor protocol LoadedSettingCell: AnyObject {
    /// Takes the value from `snapshot`, written only when it changed.
    func refresh(from snapshot: CmuxConfigSnapshot)
}

/// What a reader of one loaded setting observes: its revision moves when the value changed. Not generic, so the
/// macro's `\.revision` key path is one static object, not made at run time on each read (`swift_getKeyPath`); the
/// generic value stays in ``LoadedSetting``, which is not observed itself (main-thread ratchet `observable-generic`).
@MainActor @Observable
final class LoadedSettingRevision {
    private(set) var revision: UInt64 = 0
    func advance() { revision &+= 1 }
}

/// The value at one key path of the loaded ``CmuxConfigSnapshot``, observed on its own through its ``LoadedSettingRevision``.
@MainActor
final class LoadedSetting<Value: Equatable>: LoadedSettingCell {
    private let changes = LoadedSettingRevision()
    private var current: Value
    private let path: KeyPath<CmuxConfigSnapshot, Value>

    init(_ path: KeyPath<CmuxConfigSnapshot, Value>, in snapshot: CmuxConfigSnapshot) {
        self.path = path
        current = snapshot[keyPath: path]
    }

    // A main-actor generic class needs a nonisolated deinit while the package targets macOS 14 (as `ObservedMap`:
    // the implicit isolated deinit crashes the Release inliner). This one touches nothing.
    nonisolated deinit {}

    /// The value; a reader observes this cell's revision, so only a change of this value wakes it.
    var value: Value {
        _ = changes.revision
        return current
    }

    func refresh(from snapshot: CmuxConfigSnapshot) {
        let next = snapshot[keyPath: path]
        guard next != current else { return }
        current = next
        changes.advance()
    }
}

extension SettingsController {
    /// The loaded value at `path` (`settings.loaded(\.sidebarSections.autoNamesWorkspaces)`), observing that value
    /// only. Reading ``snapshot`` observes the whole snapshot: any edit of any key of the file re-runs the reader. A
    /// reader that is one of many (a sidebar row's label, a tab's title, one per workspace) reads its setting here,
    /// so an edit of another setting wakes none of them. Like ``snapshot``, the loaded value: a preview does not move it.
    public func loaded<Value: Equatable>(_ path: KeyPath<CmuxConfigSnapshot, Value>) -> Value {
        if let cell = loadedCells[path] as? LoadedSetting<Value> { return cell.value }
        // The first read of a path makes its cell outside any observation of the controller: no other reader wakes.
        let cell = LoadedSetting(path, in: untrackedSnapshot)
        loadedCells[path] = cell
        return cell.value
    }

    /// Moves each cell whose value the new ``snapshot`` changed (O(cells): the distinct settings read this way).
    func refreshLoadedCells() {
        for cell in loadedCells.values { cell.refresh(from: untrackedSnapshot) }
    }
}
