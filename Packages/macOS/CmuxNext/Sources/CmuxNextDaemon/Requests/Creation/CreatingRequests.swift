import Foundation

// What each creating command made, for `action.run`'s `created` list
// (DaemonCommandScope). Handles and keys are mapped to public ids by the
// control socket once the store applied the echo.

/// The reply facts the `created` rule reads (op `workspace_creation_created_objects`).
private struct CreatedReply: Encodable {
    var key: String?
    var surface: String?
    var terminalId: String?
    var screen: String?
    var groupId: String?
}

extension DaemonCreatedObject {
    /// What `command` made, as the Rust rule names it (cmux-app-workspace-creation `created_objects`).
    fileprivate static func made(by command: String, askedWorkspace: Bool = false, _ reply: CreatedReply) -> [Self] {
        struct Request: Encodable { var command: String, askedWorkspace: Bool, reply: CreatedReply }
        struct Made: Decodable { var kind: String, id: String }
        struct Reply: Decodable { var created: [Made] }
        let answer = WorkspaceCreationFFI.call(
            "created_objects", Request(command: command, askedWorkspace: askedWorkspace, reply: reply), as: Reply.self)
        return (answer?.created ?? []).compactMap { made in Kind(rawValue: made.kind).map { Self($0, made.id) } }
    }
}

extension SurfaceCreated {
    var createdObjects: [DaemonCreatedObject] {
        DaemonCreatedObject.made(by: "surface", CreatedReply(surface: surface.description, terminalId: terminalID?.rawValue))
    }
}

extension NewTabRequest: DaemonCreatingRequest {
    public func createdObjects(in response: SurfaceCreated) -> [DaemonCreatedObject] { response.createdObjects }
}

extension NewScreenRequest: DaemonCreatingRequest {
    public func createdObjects(in response: SurfaceCreated) -> [DaemonCreatedObject] { response.createdObjects }
}

extension SplitRequest: DaemonCreatingRequest {
    public func createdObjects(in response: SurfaceCreated) -> [DaemonCreatedObject] { response.createdObjects }
}

extension NewPaneRequest: DaemonCreatingRequest {
    public func createdObjects(in response: SurfaceCreated) -> [DaemonCreatedObject] { response.createdObjects }
}

extension NewColumnRequest: DaemonCreatingRequest {
    public func createdObjects(in response: SurfaceCreated) -> [DaemonCreatedObject] { response.createdObjects }
}

extension NewScreenWithSpecRequest: DaemonCreatingRequest {
    public func createdObjects(in response: Response) -> [DaemonCreatedObject] {
        DaemonCreatedObject.made(by: "screen-with-spec", CreatedReply(
            surface: response.surface.description, terminalId: response.terminalID?.rawValue,
            screen: response.screen?.description))
    }
}

extension CreateTerminalRequest: DaemonCreatingRequest {
    /// A request that asked for its workspace too (``createWorkspace``, `create-terminal-workspace-v1`) names that
    /// workspace first, by the key in the daemon's reply, as when `create-workspace` was its own request before the
    /// terminal's. A script reads the new workspace's id from `action.run`'s `created`. The daemon's reply does not
    /// say if it made the workspace: it leaves a workspace that has the key as it is, and that workspace is named
    /// too. Each caller asks with a new key (`WorkspaceCreation.create`), so the named workspace is one the run made.
    public func createdObjects(in response: CreateTerminalResult) -> [DaemonCreatedObject] {
        DaemonCreatedObject.made(by: "create-terminal", askedWorkspace: createWorkspace == true, CreatedReply(
            key: response.key.rawValue, surface: response.surface?.description,
            terminalId: response.terminalID.rawValue))
    }
}

extension NewFrontendBrowserTabRequest: DaemonCreatingRequest {
    public func createdObjects(in response: Response) -> [DaemonCreatedObject] {
        DaemonCreatedObject.made(by: "browser-tab", CreatedReply(surface: response.surface.description))
    }
}

extension CreateWorkspaceRequest: DaemonCreatingRequest {
    public func createdObjects(in response: WorkspaceMutationResult) -> [DaemonCreatedObject] {
        // The first tab a `create-workspace {first_tab}` made is created too (Open Desktop's `created` names it).
        // The pinned rule names only the workspace; its first tab is the `surface` rule's tab.
        DaemonCreatedObject.made(by: "create-workspace", CreatedReply(key: response.key.rawValue))
            + (response.firstTab.map { DaemonCreatedObject.made(by: "surface", CreatedReply(surface: $0.surface.description)) } ?? [])
    }
}

extension CreateTabGroupRequest: DaemonCreatingRequest {
    public func createdObjects(in response: TabGroupResult) -> [DaemonCreatedObject] {
        DaemonCreatedObject.made(by: "create-tab-group", CreatedReply(groupId: (response.group?.id ?? response.groupID)?.rawValue))
    }
}

extension NewConversationTabRequest: DaemonCreatingRequest {
    /// The tab it made (an agent chat, an engine page, an app page), so `action.run`'s `created`
    /// names it as a New Tab's. A replayed reply (a retry with the same mutation id) made nothing.
    public func createdObjects(in response: Response) -> [DaemonCreatedObject] {
        response.replayed ? [] : DaemonCreatedObject.made(by: "surface", CreatedReply(surface: response.surface.description))
    }
}
