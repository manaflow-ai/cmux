import CmuxNextActions
import CmuxNextSidebar

/// A row's hover pin (cx-13w3): runs the palette's, menu's and CLI's Pin/Unpin Workspace (`PinCommands`) on that row alone
/// (`closesRowOnly`; Leo 2026-11-22, "the pin button ... doesnt do anything": it pinned the window's selection).
/// `workspaceSetPinned` runs it in a named direction, as the CLI and MCP send `pinned`: a pinned row's own pin and its hover
/// Unpin only unpin, so the row never pins again where a toggle would (Leo 2026-11-29: "you cant unpin right now").
@MainActor
enum SidebarWorkspacePins {
    static func wire(_ bridge: SidebarBridge) {
        let run = { [weak bridge] (id: WorkspaceID, pinned: Bool?) in
            var invocation = ActionInvocation(target: ActionTargetRef(kind: .workspace, id: id.rawValue), origin: .user)
            (invocation.closesRowOnly, invocation.arguments["pinned"]) = (true, pinned.map { .bool($0) })
            _ = bridge?.services.registry.perform("palette.toggleWorkspacePin", invocation: invocation)
        }
        bridge.model.workspacePin = (isPinned: { [weak bridge] id in
            bridge.flatMap { b in b.services.workspace(id: id.rawValue).map { PinCommands(context: AppActionContext(services: b.services)).isWorkspacePinned($0) } } ?? false
        }, toggle: { run($0, nil) })
        bridge.model.workspaceSetPinned = { run($0, $1) }
    }
}
