import Foundation

/// A base keymap for people coming from another terminal (the old app's
/// Settings > Keyboard Shortcuts > Base Keymap): `shortcuts.bindings`
/// overrides, each different from the cmux default, so the cmux preset has
/// none and choosing it removes what another preset wrote. Shortcuts a
/// terminal shares with cmux (iTerm2's Cmd-D, Cmd-T) need no override.
public nonisolated enum ShortcutKeymapPreset: String, CaseIterable, Sendable {
    /// cmux's built-in shortcuts.
    case cmux
    /// iTerm2: Cmd-1…9 selects tabs, Cmd-Opt-1…9 workspaces, Cmd-Shift-C
    /// copy mode, Cmd-Ctrl-arrows resize panes.
    case iTerm2 = "iterm2"
    /// Terminal.app: Cmd-Opt-W closes other tabs, Cmd-Shift-I renames a tab.
    case terminal
    /// tmux's `ctrl+b` prefix, tmux windows as workspaces and panes as panes.
    case tmux

    /// The bindings this preset writes, in the hand-editable cmux.json forms
    /// (`"cmd+1"`, `["ctrl+b", "c"]`) so the file stays readable.
    public var overrides: KeyValuePairs<String, JSONValue> {
        switch self {
        case .cmux:
            return [:]
        case .iTerm2:
            return [
                "selectSurfaceByNumber": "cmd+1",
                "selectWorkspaceByNumber": "cmd+opt+1",
                "toggleTerminalCopyMode": "cmd+shift+c",
                "resizePaneLeft": "cmd+ctrl+left",
                "resizePaneRight": "cmd+ctrl+right",
                "resizePaneUp": "cmd+ctrl+up",
                "resizePaneDown": "cmd+ctrl+down",
            ]
        case .terminal:
            return [
                "closeOtherTabsInPane": "cmd+opt+w",
                "renameTab": "cmd+shift+i",
            ]
        case .tmux:
            return [
                "newTab": ["ctrl+b", "c"],
                "closeTab": ["ctrl+b", "x"],
                "closeWorkspace": ["ctrl+b", "shift+7"],
                "nextSidebarTab": ["ctrl+b", "n"],
                "prevSidebarTab": ["ctrl+b", "p"],
                "selectWorkspaceByNumber": ["ctrl+b", "1"],
                "renameWorkspace": ["ctrl+b", ","],
                "goToWorkspace": ["ctrl+b", "w"],
                "splitRight": ["ctrl+b", "shift+5"],
                "splitDown": ["ctrl+b", "shift+'"],
                "focusLeft": ["ctrl+b", "left"],
                "focusRight": ["ctrl+b", "right"],
                "focusUp": ["ctrl+b", "up"],
                "focusDown": ["ctrl+b", "down"],
                "focusNextPane": ["ctrl+b", "o"],
                "toggleSplitZoom": ["ctrl+b", "z"],
                "toggleTerminalCopyMode": ["ctrl+b", "["],
            ]
        }
    }

    /// The edits that switch `bindings` (cmux.json `shortcuts.bindings`) to
    /// this preset. A preset replaces only bindings that are absent or that
    /// some preset wrote; one the user set by hand stays and is listed in
    /// `kept`. Ownership is inferred from values, as in the old app: a
    /// binding typed by hand that equals a preset's value counts as the
    /// preset's. Rust plans it (cmux-config `app_ops/keymap.rs`, `keymap.plan`).
    public func plan(from bindings: [String: JSONValue]) -> ShortcutKeymapPlan {
        let reply = SettingsRust.answer("keymap.plan", ["preset": .string(rawValue), "bindings": .object(bindings)])
        return ShortcutKeymapPlan(preset: self, changes: ShortcutKeymapPlan.changes(reply), kept: ShortcutKeymapPlan.kept(reply))
    }

    /// The preset `bindings` is on: switching to it changes nothing and at
    /// least one of its overrides is there (cmux when none is). Nil when the
    /// file mixes presets (Rust `keymap.active`).
    public static func active(in bindings: [String: JSONValue]) -> ShortcutKeymapPreset? {
        SettingsRust.answer("keymap.active", ["bindings": .object(bindings)])["preset"]?.stringValue.flatMap(Self.init(rawValue:))
    }
}

/// The `shortcuts.bindings` edits that switch cmux.json to a keymap preset.
public nonisolated struct ShortcutKeymapPlan: Sendable, Equatable {
    public nonisolated struct Change: Sendable, Equatable {
        public let actionID: String
        /// The value to write, or nil to remove the override so the cmux
        /// default applies again.
        public let write: JSONValue?

        public init(actionID: String, write: JSONValue?) {
            self.actionID = actionID
            self.write = write
        }
    }

    public let preset: ShortcutKeymapPreset
    public let changes: [Change]
    /// Actions the preset would change but the user set by hand, left alone.
    public let kept: [String]

    public var isEmpty: Bool { changes.isEmpty }

    /// A Rust plan's `changes` (`[{action, write?}]`).
    static func changes(_ reply: JSONValue) -> [Change] {
        (reply["changes"]?.arrayValue ?? []).compactMap { item in
            item["action"]?.stringValue.map { Change(actionID: $0, write: item["write"]) }
        }
    }

    /// A Rust plan's `kept`.
    static func kept(_ reply: JSONValue) -> [String] {
        reply["kept"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}
