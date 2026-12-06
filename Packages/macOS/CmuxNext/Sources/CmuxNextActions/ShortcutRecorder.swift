public import AppKit
import CmuxNextCompat

/// Records a chord for one action and decides, with the registry's
/// `assessShortcut`, whether it is saved at once, asks first (a conflict
/// with another action, a browser chord, a Ghostty keybind) or is refused
/// (no Command or Control, a macOS chord, a system action's chord, a
/// numbered family). The palette's Cmd-K editor and the Settings window's
/// Keyboard section both run this one recorder; each keeps the state where
/// its view observes it (`state` / `setState`) and shows the notice
/// `didFinish` hands it. Every key-down while it records is consumed by the
/// owner, so none reaches a menu, a field or a terminal.
@MainActor public final class ShortcutRecorder {
    public let registry: ActionRegistry
    public weak var editor: (any ShortcutRecorderEditing)?
    private let readState: () -> ShortcutRecorderState?
    private let writeState: (ShortcutRecorderState?) -> Void
    private let didFinish: (ActionID, String?) -> Void

    /// `state`/`setState` read and write the owner's observable copy;
    /// `didFinish` runs once the recorder closed, with the notice to show
    /// (nil after Cancel).
    public init(registry: ActionRegistry,
                state: @escaping () -> ShortcutRecorderState?,
                setState: @escaping (ShortcutRecorderState?) -> Void,
                didFinish: @escaping (ActionID, String?) -> Void) {
        self.registry = registry
        self.readState = state
        self.writeState = setState
        self.didFinish = didFinish
    }

    public var state: ShortcutRecorderState? { readState() }

    /// Opens the recorder for `id`. False when there is nothing to save to.
    @discardableResult
    public func begin(_ id: ActionID) -> Bool {
        guard editor != nil, let descriptor = registry.descriptor(for: id) else { return false }
        writeState(ShortcutRecorderState(
            actionID: descriptor.id, actionTitle: descriptor.title, currentKeycaps: registry.shortcutKeycaps(for: descriptor.id),
            message: ShortcutRecorderStrings.recorderPrompt, hasDefault: descriptor.defaultShortcut != nil || descriptor.defaultChord != nil))
        setOpen(true)
        return true
    }

    /// Closes without a change.
    public func cancel() { finish(notice: nil) }

    /// A key-down while recording: `shortcut` is the chord with the base
    /// (unshifted) key, `keyCode` the physical key. Always consumed.
    @discardableResult
    public func handle(_ shortcut: Shortcut, keyCode: UInt16, event: NSEvent? = nil) -> Bool {
        guard var state = readState() else { return false }
        let bare = shortcut.modifiers.isEmpty
        // Return or Enter answers a pending prompt; any other Return chord is recorded.
        // (A `where` after `case 36, 76` would guard only 76.)
        let answers = state.pending != nil && (bare || shortcut.modifiers == .option)
        switch keyCode {
        case 53 where bare:
            finish(notice: nil)
        case 51, 117:
            if bare { choose(.remove) } else if shortcut.modifiers == .shift { choose(.restoreDefault) } else { record(shortcut, event: event, into: &state) }
        case 36 where answers, 76 where answers:
            let pending = state.pending
            let primary: ShortcutRecorderOption = pending?.owners.isEmpty == true ? .save : (pending?.canReplace == true ? .replace : .keepBoth)
            choose(shortcut.modifiers == .option ? .keepBoth : primary)
        default:
            record(shortcut, event: event, into: &state)
        }
        return true
    }

    /// A click on an option, or the key for it.
    public func choose(_ option: ShortcutRecorderOption) {
        guard let state = readState() else { return }
        switch option {
        case .cancel:
            finish(notice: nil)
        case .remove:
            apply([replacingPrimary(state.actionID, with: nil)], notice: ShortcutRecorderStrings.shortcutRemoved)
        case .restoreDefault:
            restoreDefault(state)
        case .save, .replace, .keepBoth:
            guard let pending = state.pending else { return }
            if option == .keepBoth, !pending.canKeepBoth { return }
            if option == .replace, !pending.canReplace { return }
            let unbind = option == .keepBoth ? [] : pending.owners
            switch pending {
            case .set(let shortcut, _, _, _):
                let changes = [replacingPrimary(state.actionID, with: shortcut)] + unbind.map { unbinding($0, from: shortcut) }
                apply(changes, notice: savedNotice(shortcut, removedFrom: unbind))
            case .restoreDefault(let shortcut, _, _, _):
                commitRestore(state.actionID, unbinding: unbind, from: shortcut)
            }
        }
    }

    // MARK: Steps

    private func record(_ shortcut: Shortcut, event: NSEvent?, into state: inout ShortcutRecorderState) {
        state.recorded = shortcut
        state.pending = nil
        if registry.effectiveShortcut(for: state.actionID) == shortcut {
            return finish(notice: ShortcutRecorderStrings.shortcutUnchanged(shortcut.displayString))
        }
        let environment = editor?.environment(for: event) ?? ShortcutEditEnvironment()
        switch registry.assessShortcut(shortcut, for: state.actionID, environment: environment) {
        case .refused(let refusal):
            state.message = message(for: refusal, shortcut: shortcut, id: state.actionID)
        case .available(let notes) where notes.isEmpty:
            writeState(state)
            return apply([replacingPrimary(state.actionID, with: shortcut)], notice: savedNotice(shortcut, removedFrom: []))
        case .available(let notes):
            state.pending = .set(shortcut, owners: [], canKeepBoth: false)
            state.message = notes.map { self.note($0, shortcut: shortcut) }.joined(separator: " ")
        case .conflict(let owners, let canKeepBoth, let canReplace, let notes):
            state.pending = .set(shortcut, owners: owners, canKeepBoth: canKeepBoth, canReplace: canReplace)
            state.message = ([conflict(shortcut, owners: owners, canKeepBoth: canKeepBoth)] + notes.map { self.note($0, shortcut: shortcut) })
                .joined(separator: " ")
        }
        writeState(state)
    }

    private func restoreDefault(_ state: ShortcutRecorderState) {
        guard let shortcut = registry.descriptor(for: state.actionID)?.defaultShortcut else {
            return commitRestore(state.actionID, unbinding: [])
        }
        var state = state
        state.recorded = shortcut
        switch registry.assessShortcut(shortcut, for: state.actionID, environment: editor?.environment(for: nil) ?? ShortcutEditEnvironment()) {
        case .conflict(let owners, let canKeepBoth, let canReplace, _):
            state.pending = .restoreDefault(shortcut, owners: owners, canKeepBoth: canKeepBoth, canReplace: canReplace)
            state.message = conflict(shortcut, owners: owners, canKeepBoth: canKeepBoth)
            writeState(state)
        case .refused, .available:
            // A catalog default is valid by construction (the catalog tests).
            commitRestore(state.actionID, unbinding: [])
        }
    }

    private func commitRestore(_ id: ActionID, unbinding others: [ActionID], from shortcut: Shortcut? = nil) {
        registry.removeShortcutOverride(for: id)
        let changes = others.map { other in shortcut.map { unbinding(other, from: $0) } ?? ShortcutChange(other, nil) }
        let fewer = changes.filter { $0.keys != nil }
        for change in changes { set(change) }
        editor?.restoreDefault(id, unbinding: changes.filter { $0.keys == nil }.map(\.id))
        if !fewer.isEmpty { editor?.save(fewer) }
        finish(notice: ShortcutRecorderStrings.defaultRestored)
    }

    /// The native recorder displays the primary key. Editing that key keeps
    /// the other rows, just as editing it in the Keyboard Shortcuts page does.
    private func replacingPrimary(_ id: ActionID, with shortcut: Shortcut?) -> ShortcutChange {
        guard let keys = registry.configuredShortcuts(for: id), keys.count > 1 else {
            return ShortcutChange(id, shortcut)
        }
        let primary = shortcut.map { [[$0]] } ?? []
        return ShortcutChange(id, keys: primary + keys.dropFirst().filter { !primary.contains($0) })
    }

    /// Taking `shortcut` from `owner`: only that key when it is one of
    /// several cmux.json gives `owner` (`{"any": [...]}`), else every key.
    private func unbinding(_ owner: ActionID, from shortcut: Shortcut) -> ShortcutChange {
        guard let keys = registry.configuredShortcuts(for: owner), keys.count > 1, keys.contains([shortcut]) else {
            return ShortcutChange(owner, nil)
        }
        return ShortcutChange(owner, keys: keys.filter { $0 != [shortcut] })
    }

    private func set(_ change: ShortcutChange) {
        if let keys = change.keys {
            registry.setConfiguredShortcuts(keys, for: change.id)
        } else {
            registry.setShortcutOverride(change.shortcut, for: change.id)
        }
    }

    /// Updates the registry at once (rows and menus change now; the file
    /// watcher confirms), then writes cmux.json.
    private func apply(_ changes: [ShortcutChange], notice: String) {
        for change in changes { set(change) }
        editor?.save(changes)
        finish(notice: notice)
    }

    private func finish(notice: String?) {
        guard let state = readState() else { return }
        writeState(nil)
        setOpen(false)
        didFinish(state.actionID, notice)
    }

    /// The owner dropped the recorder's state itself (the palette hid or
    /// changed page): stop counting it as open, without a notice.
    public func abandon() { setOpen(false) }

    /// Counts this recorder among the open ones; `.recordingShortcut` holds
    /// while any is open, so the Settings and palette recorders can overlap.
    private func setOpen(_ open: Bool) {
        if open {
            registry.openShortcutRecorders.insert(ObjectIdentifier(self))
        } else {
            registry.openShortcutRecorders.remove(ObjectIdentifier(self))
        }
        if registry.openShortcutRecorders.isEmpty {
            registry.context.remove(.recordingShortcut)
        } else {
            registry.context.insert(.recordingShortcut)
        }
    }

    // MARK: Text

    private func titles(_ ids: [ActionID]) -> String { ShortcutAssessmentText(registry).titles(ids) }

    private func savedNotice(_ shortcut: Shortcut, removedFrom owners: [ActionID]) -> String {
        owners.isEmpty ? ShortcutRecorderStrings.shortcutSaved(shortcut.displayString)
            : ShortcutRecorderStrings.shortcutSavedReplacing(shortcut.displayString, titles(owners))
    }

    private func conflict(_ shortcut: Shortcut, owners: [ActionID], canKeepBoth: Bool) -> String {
        ShortcutAssessmentText(registry).conflict(shortcut, owners: owners, canKeepBoth: canKeepBoth)
    }

    private func message(for refusal: ShortcutRefusal, shortcut: Shortcut, id: ActionID) -> String {
        ShortcutAssessmentText(registry).refusal(refusal, shortcut: shortcut, id: id)
    }

    private func note(_ note: ShortcutNote, shortcut: Shortcut) -> String {
        switch note {
        case .chromeChord(let cmuxWins):
            cmuxWins ? ShortcutRecorderStrings.shortcutTakesChromeChord(shortcut.displayString)
                : ShortcutRecorderStrings.shortcutLeavesChromeChord(shortcut.displayString)
        case .ghosttyKeybind(let name):
            ShortcutRecorderStrings.shortcutBeatsGhostty(name)
        }
    }
}

extension ShortcutRecorder {
    /// The recorder's view of a key-down: the base key (Cmd-Shift-[ is `[`
    /// with Shift, as catalog shortcuts are written) and its modifiers.
    /// With `qwerty` (`app.shortcutLayout` Keep QWERTY Positions), a Command or Control key is its US QWERTY key.
    public static func shortcut(for event: NSEvent, qwerty: Bool = false) -> Shortcut {
        if let key = Shortcut.qwertyKey(for: event, qwerty: qwerty) { return Shortcut(key, modifiers: event.modifierFlags) }
        let base = event.shortcutUnshiftedCharacters?.lowercased()
        let key = base.flatMap { $0.isEmpty ? nil : $0 } ?? event.shortcutCharactersIgnoringModifiers?.lowercased() ?? ""
        return Shortcut(key, modifiers: event.modifierFlags)
    }
}
