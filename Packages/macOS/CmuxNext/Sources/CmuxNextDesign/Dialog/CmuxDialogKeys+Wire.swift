// The dialog's keyboard and key rules live in cmux-design-core (src/dialog/keys.rs, ops `dialog.*`); these are the
// requests and replies they read and give, as camelCase JSON.

/// A button as the rules read it (keys.rs `Button`): its id, role, Command key and whether a key may press it.
nonisolated struct DialogWireButton: Encodable, Sendable {
    let id: String
    let role: String
    let key: String?
    let personOnly: Bool
    let isEnabled: Bool

    init(_ button: CmuxDialogButton) {
        id = button.id
        role = button.role.rawValue
        key = button.key.map(String.init)
        personOnly = button.personOnly
        isEnabled = button.isEnabled
    }
}

/// A spec as the key rules read it (keys.rs `Spec`): its buttons, identifier and layout.
nonisolated struct DialogWireSpec: Encodable, Sendable {
    let buttons: [DialogWireButton]
    let identifier: String?
    let layout: String

    init(_ spec: CmuxDialogSpec) {
        buttons = spec.buttons.map(DialogWireButton.init)
        identifier = spec.identifier
        layout = spec.layout.rawValue
    }
}

extension CmuxDialogKeys.Key {
    /// keys.rs `Key`'s JSON: `return`, `escape`, `tab`, else the character.
    nonisolated var wireName: String {
        switch self {
        case .return: "return"
        case .escape: "escape"
        case .tab: "tab"
        case .character(let character): String(character)
        }
    }

    nonisolated init?(wireName: String) {
        switch wireName {
        case "return": self = .return
        case "escape": self = .escape
        case "tab": self = .tab
        default:
            guard let character = wireName.first else { return nil }
            self = .character(character)
        }
    }
}

/// keys.rs `Action`: `{kind: press, id}`, `{kind: focusNext}`, `{kind: focusPrevious}`.
nonisolated struct DialogWireAction: Decodable, Sendable {
    let kind: String
    let id: String?

    var action: CmuxDialogKeys.Action? {
        switch kind {
        case "press": id.map(CmuxDialogKeys.Action.press)
        case "focusNext": .focusNext
        case "focusPrevious": .focusPrevious
        default: nil
        }
    }
}

/// keys.rs `HintReply`, read for its `hint`: `{kind: return | escape | command, character}`.
nonisolated struct DialogWireHint: Decodable, Sendable {
    nonisolated struct Hint: Decodable, Sendable {
        let kind: String
        let character: String?
    }

    let hint: Hint

    var keyHint: CmuxDialogKeyHint? {
        switch hint.kind {
        case "return": .return
        case "escape": .escape
        case "command": hint.character?.first.map(CmuxDialogKeyHint.command)
        default: nil
        }
    }
}

/// A button in a spec (`dialog.hint`, `dialog.shownHint`).
nonisolated struct DialogWireButtonInSpec: Encodable, Sendable {
    let button: DialogWireButton
    let spec: DialogWireSpec

    init(_ button: CmuxDialogButton, _ spec: CmuxDialogSpec) {
        self.button = DialogWireButton(button)
        self.spec = DialogWireSpec(spec)
    }

    /// The hint `op` gives for this button.
    func hint(_ op: String) -> CmuxDialogKeyHint? {
        DesignCore.value(op, self, else: DialogWireHint?.none)?.keyHint
    }
}
