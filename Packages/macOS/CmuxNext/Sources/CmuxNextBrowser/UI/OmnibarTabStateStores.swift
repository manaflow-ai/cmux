public import AppKit
public import CmuxNextDesign
import CmuxNextWakeups

/// Per-tab omnibar state for a pane's shared compact address field (`PaneTabRowFieldRow.ownRow`).
/// Every non-browser tab (terminal, agent chat, Home, non-Markdown internal page) in compact layout
/// shares one `NewTabOmnibarRow` view per pane, so tab switches must save the leaving tab's resting
/// `OmnibarState`, drop closed tabs, and restore the incoming tab's own state.
@MainActor
public final class PaneOwnOmnibarStates {
    private var states: [String: OmnibarState] = [:]
    /// The tab key whose omnibar state is currently loaded into `ownRow`.
    public private(set) var boundTabKey: String?
    /// True when any tab has saved compact omnibar state (lets callers skip tab-set scans when empty).
    public var hasSavedStates: Bool { !states.isEmpty }

    public init() {}
    nonisolated deinit {}

    /// Updates `boundTabKey` in O(1) when no `ownRow` exists and no saved states need pruning.
    public func noteTab(_ tabKey: String?) { boundTabKey = tabKey }

    /// Binds a freshly created `ownRow` to `currentTabKey` and restores any saved state for it.
    public func bindNewRow(_ row: NewTabOmnibarRow, to currentTabKey: String?) {
        boundTabKey = currentTabKey
        row.key = currentTabKey ?? ""
        if let currentTabKey, let saved = states[currentTabKey] {
            row.restoreOmnibarState(saved)
        } else {
            row.resetOmnibarState()
            row.key = currentTabKey ?? ""
        }
    }

    /// Saves the leaving tab's state (when still live in the pane), prunes closed tabs, and loads
    /// `nextKey`'s own state into `row`. `liveTabKeys` is evaluated lazily only when saving or pruning
    /// so clean tab switches allocate nothing.
    public func switchTab(from leavingKey: String?, to nextKey: String?, standsInForNext: Bool,
                          liveTabKeys: @autoclosure () -> Set<String>, row: NewTabOmnibarRow?) {
        var cachedLive: Set<String>?
        switchTab(from: leavingKey, to: nextKey, standsInForNext: standsInForNext, isTabLive: { key in
            if let cachedLive { return cachedLive.contains(key) }
            let computed = liveTabKeys()
            cachedLive = computed
            return computed.contains(key)
        }, row: row)
    }

    /// Zero-allocation variant of `switchTab`: checks liveness per key only when saving or pruning.
    public func switchTab(from leavingKey: String?, to nextKey: String?, standsInForNext: Bool,
                          isTabLive: (String) -> Bool, row: NewTabOmnibarRow?) {
        let previousKey = boundTabKey ?? leavingKey
        if standsInForNext, let nextKey {
            if let previousKey, previousKey != nextKey, let carried = states.removeValue(forKey: previousKey) {
                states[nextKey] = carried
            }
            boundTabKey = nextKey
            row?.key = nextKey
            prune(keeping: isTabLive, alsoKeeping: nextKey)
            return
        }
        if let row {
            let resting = row.saveAndEndEditingForTabSwitch()
            if let previousKey, !previousKey.isEmpty, Self.hasUserState(resting) {
                if isTabLive(previousKey) { states[previousKey] = resting } else { states.removeValue(forKey: previousKey) }
            } else if let previousKey {
                states.removeValue(forKey: previousKey)
            }
            if let nextKey, let saved = states[nextKey] {
                row.restoreOmnibarState(saved)
            } else {
                row.resetOmnibarState()
            }
            row.key = nextKey ?? ""
        }
        boundTabKey = nextKey
        prune(keeping: isTabLive, alsoKeeping: nextKey)
    }

    /// Ends editing and persists the current tab's resting state before `ownRow` hides.
    /// When `deferKeyboardResign` is true (called from `NSView.layout()`), avoids synchronously toggling
    /// responder/constraints inside layout while still dismissing the suggestion card and saving state now.
    public func hide(row: NewTabOmnibarRow, currentTabKey: String?, liveTabKeys: @autoclosure () -> Set<String>, deferKeyboardResign: Bool = false) {
        hide(row: row, currentTabKey: currentTabKey, isTabLive: { liveTabKeys().contains($0) }, deferKeyboardResign: deferKeyboardResign)
    }

    /// Zero-allocation variant of `hide` that checks liveness of only the owning tab key.
    public func hide(row: NewTabOmnibarRow, currentTabKey: String?, isTabLive: (String) -> Bool, deferKeyboardResign: Bool = false) {
        let bar = row.chrome.addressBar
        let hadEditor = bar.field.currentEditor() != nil || row.holdsKeyboard
        let ownerKey = boundTabKey ?? currentTabKey
        if !hadEditor && !bar.isEditing && bar.controller.isCleanEmptyIdle && !bar.pendingSearch
            && ownerKey == currentTabKey && ownerKey.flatMap({ states[$0] }) == nil {
            return
        }
        let resting = row.saveAndEndEditingForTabSwitch(resignKeyboard: !deferKeyboardResign)
        if deferKeyboardResign, hadEditor {
            AfterFrameCommit().run { [weak row] in
                guard let row, row.isHidden, row.holdsKeyboard else { return }
                row.handKeyboardToWindow()
            }
        }
        if let ownerKey, !ownerKey.isEmpty, isTabLive(ownerKey) {
            if Self.hasUserState(resting) { states[ownerKey] = resting } else { states.removeValue(forKey: ownerKey) }
        } else {
            if let ownerKey { states.removeValue(forKey: ownerKey) }
            row.resetOmnibarState(resignKeyboard: !deferKeyboardResign)
            row.key = ""
            boundTabKey = nil
        }
    }

    public func prune(keeping liveTabKeys: Set<String>, alsoKeeping extraKey: String? = nil) {
        prune(keeping: { liveTabKeys.contains($0) }, alsoKeeping: extraKey)
    }

    public func prune(keeping isTabLive: (String) -> Bool, alsoKeeping extraKey: String? = nil) {
        guard !states.isEmpty else { return }
        var dead: [String] = []
        for key in states.keys where key != extraKey && !isTabLive(key) { dead.append(key) }
        for key in dead { states.removeValue(forKey: key) }
    }

    public func reset() {
        states.removeAll()
        boundTabKey = nil
    }

    /// Exposed for unit tests inspecting saved per-tab omnibar text.
    public func savedState(for tabKey: String) -> OmnibarState? {
        states[tabKey]
    }

    private static func hasUserState(_ state: OmnibarState) -> Bool {
        state.retainedText?.isEmpty == false || state.keyword != nil
    }
}

/// Per-tab omnibar state for pooled / stolen New Tab views (`NewTabOmnibarRow`), keyed by exact
/// tab identity so recycling or stealing an off-screen New Tab page never leaks typed omnibar state
/// across tabs or workspaces.
@MainActor
public final class NewTabOmnibarStateStore<Key: Hashable> {
    public struct Snapshot: Equatable {
        public var omnibar: OmnibarState
        public var isOmnibarHidden: Bool
    }

    private var states: [Key: Snapshot] = [:]

    public init() {}
    nonisolated deinit {}

    /// Saves `row`'s omnibar state under `key` (when non-empty) and resets the row clean before its
    /// view is handed to another tab or workspace.
    public func saveAndReset(row: NewTabOmnibarRow?, for key: Key) {
        guard let row else { return }
        save(row, for: key)
        row.resetOmnibarState()
        (row.key, row.machine, row.entry.state.profileBadge) = ("", nil, nil)
    }

    /// Rebinds an existing `NewTabOmnibarRow` from its previous tab (if any) to `key`.
    /// Same-tab re-attaches keep live editing/focus untouched while upgrading canonical `key`/`machine`;
    /// different tabs save & restore (consuming the restored snapshot).
    public func rebind(_ row: NewTabOmnibarRow, to key: String, machine: String?, incoming: Key,
                       resolvePrevious: (String, String?) -> Key, afterRebind: (NewTabOmnibarRow) -> Void) {
        if !row.key.isEmpty {
            let previous = resolvePrevious(row.key, row.machine ?? machine)
            if previous == incoming {
                (row.key, row.machine) = (key, machine)
                afterRebind(row)
                return
            }
            save(row, for: previous)
        }
        if !key.isEmpty, let saved = states.removeValue(forKey: incoming) {
            row.restoreOmnibarState(saved.omnibar, isOmnibarHidden: saved.isOmnibarHidden)
        } else {
            row.resetOmnibarState()
        }
        (row.key, row.machine) = (key, machine)
        afterRebind(row)
    }

    /// Restores (and consumes) any previously saved New Tab omnibar state into a newly created row.
    public func restoreIfSaved(_ row: NewTabOmnibarRow, for key: Key) {
        guard let saved = states.removeValue(forKey: key) else { return }
        row.restoreOmnibarState(saved.omnibar, isOmnibarHidden: saved.isOmnibarHidden)
    }

    /// Migrates saved state (and live row key) when a provisional New Tab rekeys to its daemon tab id.
    public func rekey(from oldKey: Key, to newKey: Key, oldTabKey: String, newTabKey: String, row: NewTabOmnibarRow?) {
        if let saved = states.removeValue(forKey: oldKey) {
            states[newKey] = saved
        }
        if let row, row.key == oldTabKey {
            row.key = newTabKey
        }
    }

    /// Drops saved state when a New Tab closes or converts permanently.
    public func release(_ key: Key) {
        states.removeValue(forKey: key)
    }

    public func snapshot(for key: Key) -> Snapshot? {
        states[key]
    }

    private func save(_ row: NewTabOmnibarRow, for key: Key) {
        let resting = row.saveAndEndEditingForTabSwitch()
        let hidden = row.chrome.isOmnibarHidden
        if resting.retainedText?.isEmpty == false || resting.keyword != nil || hidden {
            states[key] = Snapshot(omnibar: resting, isOmnibarHidden: hidden)
        } else {
            states.removeValue(forKey: key)
        }
    }
}
