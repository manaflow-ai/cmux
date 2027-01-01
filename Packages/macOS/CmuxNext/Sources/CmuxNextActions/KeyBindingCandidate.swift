package import AppKit

/// A shortcut a key-down resolves to, before the tier check.
package nonisolated struct KeyBindingCandidate: Equatable, Sendable {
    package enum Source: Equatable, Sendable {
        /// A binding table entry (catalog default or cmux.json).
        case registry(argument: String?)
        /// A Ghostty keybind routed to a registry action.
        case ghostty(arguments: [String: ActionValue])
    }

    package let id: ActionID
    package let tier: ActionKeyTier
    package let source: Source
    package let arguments: [String: ActionValue]

    package init(id: ActionID, tier: ActionKeyTier, source: Source, arguments: [String: ActionValue] = [:]) {
        self.id = id
        self.tier = tier
        self.source = source
        self.arguments = arguments
    }

    package var isNumberedTab: Bool {
        guard case .registry = source else { return false }
        return id == "selectSurfaceByNumber"
    }
}

extension Shortcut {
    package var isOptionDigit: Bool {
        modifiers == .option && key.count == 1 && ("1"..."9").contains(key)
    }

    /// Check before collecting window facts. Option-1 can type “¡”, so use the unmodified key.
    package static func isOptionDigit(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.option), let key = event.charactersIgnoringModifiers else { return false }
        return Shortcut(key, modifiers: event.modifierFlags).isOptionDigit
    }
}
