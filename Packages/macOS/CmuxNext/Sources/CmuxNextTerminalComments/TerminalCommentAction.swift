public import CmuxNextActions

/// Adds the optional terminal-comment behavior to the existing selection-to-draft action.
///
/// The app owns target lookup and the comment effect; this module owns the decoration so the
/// deferred Labs binding cannot replace or register a second action.
@MainActor
public struct TerminalCommentAction {
    public init() {}
    public static let selectionID: ActionID = "terminal.sendSelectionToChat"

    public static func decorateSelection(
        in registry: ActionRegistry,
        enabled: @escaping @MainActor () -> Bool,
        targetReason: @escaping @MainActor (ActionInvocation) -> String?,
        comment: @escaping @MainActor (ActionInvocation) -> ActionEffect
    ) {
        guard var action = registry.action(for: selectionID), let draft = action.effect else { return }
        action.effect = { invocation in
            enabled() ? comment(invocation) : draft(invocation)
        }
        registry.register(action)
        ActionTargetVisibility.gate(selectionID, in: registry) { invocation in
            enabled() ? targetReason(invocation) : nil
        }
        ActionTargetTitles.set(selectionID, in: registry) { _ in
            enabled() ? TerminalCommentStrings.menuTitle : nil
        }
    }
}
