public import AppKit
public import CmuxNextActions

/// The move rows a chat's place picker offers. The pointer menu intentionally omits these rows,
/// while the picker still needs the same action targets, visibility and machine scoping.
public enum AgentPaneChatMoveItems {
    public static let actionIDs: [ActionID] = ["cloudMove", "cloudBringBack"]

    @MainActor
    public static func make(registry: ActionRegistry?, tab: String, hidden: Set<ActionID>, machine: String?) -> [NSMenuItem] {
        guard let registry else { return [] }
        let entries = actionIDs.filter { !hidden.contains($0) }.map(ContextMenuEntry.action)
        guard !entries.isEmpty else { return [] }
        return registry.contextMenuItems(for: .agentChat, target: ActionTargetRef(kind: .tab, id: tab), entries: entries, machineID: machine)
    }
}
