public import AppKit
public import CmuxNextDesign

/// Per-tab omnibar state for a pane's shared compact address field (`PaneTabRowFieldRow.ownRow`).
/// Every non-browser tab (terminal, agent chat, Home, non-Markdown internal page) in compact layout
/// shares one `NewTabOmnibarRow` view per pane, so tab switches must save the leaving tab's resting
/// `OmnibarState`, drop closed tabs, and restore the incoming tab's own state.
@MainActor
public final class PaneOwnOmnibarStates {
    private var states: [String: OmnibarState] = [:]
    /// The tab key whose omnibar state is currently loaded into `ownRow`.
    public private(set) var boundTabKey: String?

    public init() {}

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
    /// `nextKey`'s own state into `row`. When `standsInForNext` is true (a provisional tab replaced
    /// by its daemon tab), live typing and focus stay intact under the new key.
    public func switchTab(from leavingKey: String?, to nextKey: String?, standsInForNext: Bool,
                          liveTabKeys: Set<String>, row: NewTabOmnibarRow?) {
        let previousKey = boundTabKey ?? leavingKey
        if standsInForNext, let nextKey {
            if let previousKey, previousKey != nextKey, let carried = states.removeValue(forKey: previousKey) {
                states[nextKey] = carried
            }
            boundTabKey = nextKey
            row?.key = nextKey
            prune(keeping: liveTabKeys.union([nextKey]))
            return
        }
        if let row {
            let resting = row.saveAndEndEditingForTabSwitch()
            if let previousKey, !previousKey.isEmpty, liveTabKeys.contains(previousKey), Self.hasUserState(resting) {
                states[previousKey] = resting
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
        prune(keeping: nextKey.map { liveTabKeys.union([$0]) } ?? liveTabKeys)
    }

    /// Ends editing and persists the current tab's resting state before `ownRow` hides.
    /// When `deferKeyboardResign` is true (called from `NSView.layout()`), avoids synchronously toggling
    /// responder/constraints inside layout while still dismissing the suggestion card and saving state now.
    public func hide(row: NewTabOmnibarRow, currentTabKey: String?, liveTabKeys: Set<String>, deferKeyboardResign: Bool = false) {
        let hadEditor = row.chrome.addressBar.editsAsFirstResponder
        let resting = row.saveAndEndEditingForTabSwitch(resignKeyboard: !deferKeyboardResign)
        if deferKeyboardResign, hadEditor {
            // task-owner: one turn to resign the hidden row's field editor outside NSView.layout().
            Task { @MainActor [weak row] in
                guard let row, row.isHidden, let window = row.window,
                      let responder = window.firstResponder as? NSView, responder.isDescendant(of: row) else { return }
                FocusRoute(.system, "hidden compact omnibar resigns keyboard").moveKeyboard(in: window, to: nil)
            }
        }
        let ownerKey = boundTabKey ?? currentTabKey
        if let ownerKey, !ownerKey.isEmpty, liveTabKeys.contains(ownerKey) {
            if Self.hasUserState(resting) { states[ownerKey] = resting } else { states.removeValue(forKey: ownerKey) }
        } else {
            if let ownerKey { states.removeValue(forKey: ownerKey) }
            row.resetOmnibarState()
            row.key = ""
            boundTabKey = nil
        }
    }

    public func prune(keeping liveTabKeys: Set<String>) {
        guard !states.isEmpty else { return }
        states = states.filter { liveTabKeys.contains($0.key) }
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
