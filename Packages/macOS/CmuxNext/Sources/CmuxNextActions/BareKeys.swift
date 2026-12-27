// Bare keys (no Command, Control or Option: `j`, `G`, `/`, `g g`, `] f`) in pages that own
// them (R59 with hq-48, K1 of plans/cmux-next/customization.md): everywhere else a bare key is
// typing. One rule set for every client and the daemon's keybindings.json reader
// (cmux-config `keybindings::bare`), pinned by `schemas/keybindings/keybinding-vectors.json`:
//
// - an entry whose first key is bare binds only when its `when` requires a bare-key context
//   (one of ``ActionContext/bareKeyOwnerKeys`` as an `&&` term) and requires none that can hold
//   while a text field has the keyboard (``KeyContext/textFieldKeys``); a `||` at the top proves
//   nothing, so it is refused (``WhenClause/allowsBareKeys``);
// - such a sequence arms only while the context owns bare keys (``KeyContext/ownsBareKeys``).
//
// A user key mode (``KeyContext/keyMode``, design/key-modes.md) is a bare-key owner too: a `when`
// that requires `keyMode == 'name'` (or `keyMode`) as an `&&` term may bind bare keys, and they
// arm in any focus but a text field while that mode is on.

extension ActionContext {
    /// The context keys of ``bareKeyOwners``.
    public nonisolated static let bareKeyOwnerKeys: Set<String> = Set(bareKeyOwnerKeyList)
    nonisolated static let bareKeyOwnerKeyList: [String] = keyNames.filter { bareKeyOwners.contains($0.0) }.map(\.1)
}

extension KeyContext {
    /// Context keys that can hold while a text field (native or in a page) has the keyboard.
    public nonisolated static let textFieldKeys: Set<String> = [
        textInputFocus, "textBoxFocused", "omnibarFocused", "terminalFocused", "agentPaneFocused",
        "codeEditorFocused", "markdownEditorFocused", "browserFocused",
    ]

    /// The focused page owns bare keys now: a bare-key context holds and no text field (native or
    /// in the page) has the keyboard.
    public nonisolated var ownsBareKeys: Bool {
        if values[KeyContext.textInputFocus] == .bool(true) { return false }
        if inKeyMode { return true }
        for key in ActionContext.bareKeyOwnerKeyList {
            if values[key]?.isTruthy == true { return true }
        }
        return false
    }

    /// A user key mode is on (``KeyContext/keyMode`` names one).
    public nonisolated var inKeyMode: Bool {
        if case .string(let mode)? = self[KeyContext.keyMode] { return !mode.isEmpty }
        return false
    }
}

extension Shortcut {
    /// No Command, Control or Option (Shift is part of the key: G, ?).
    public nonisolated var isBare: Bool {
        modifiers.isDisjoint(with: [.command, .control, .option])
    }
}

extension WhenClause {
    /// Whether an entry whose first key is bare may bind under this clause: it requires a bare-key
    /// owner (or a user key mode: `keyMode == 'name'`, `keyMode`) as an `&&` term and no key that
    /// holds while a text field has the keyboard.
    public nonisolated var allowsBareKeys: Bool {
        var owned = false
        let allowed = allConjuncts { term in
            let key: String
            switch term {
            case .has(let name): key = name
            case .equals(KeyContext.keyMode, let mode) where !mode.text.isEmpty: key = KeyContext.keyMode
            default: return true
            }
            if KeyContext.textFieldKeys.contains(key) { return false }
            if !owned && (key == KeyContext.keyMode || ActionContext.bareKeyOwnerKeys.contains(key)) {
                owned = true
            }
            return true
        }
        return allowed && owned
    }

    /// Whether this clause holds only in a user key mode (`keyMode == 'name'` or `keyMode` as an `&&` term).
    public nonisolated var requiresKeyMode: Bool {
        !allConjuncts { term in
            switch term {
            case .has(KeyContext.keyMode): return false
            case .equals(KeyContext.keyMode, let mode) where !mode.text.isEmpty: return false
            default: return true
            }
        }
    }
}
