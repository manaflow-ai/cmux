/// A workspace that does not exist yet and gets made with its first terminal: once the connection took it
/// (``DaemonConnection/makesWorkspace(with:)``), its first-terminal request for ``key``
/// (``DaemonConnection/createTerminalWaitingForStart(_:)``) asks the daemon to make the workspace too
/// (`create-terminal-workspace-v1`), so the two are one request. A daemon without the capability does not take
/// it (its caller sends `create-workspace` first).
///
/// ```swift
/// if await !connection.makesWorkspace(with: NewTerminalWorkspace(key: key, name: "shell")) {
///     try await connection.createWorkspaceWaitingForReply(name: "shell", key: key)
/// }
/// try await connection.createTerminalWaitingForStart(in: key, cwd: nil)
/// ```
public struct NewTerminalWorkspace: Sendable, Equatable {
    /// The key of the workspace to make.
    public let key: WorkspaceKey
    /// Its name; nil: the daemon names it.
    public let name: String?

    /// - Parameters:
    ///   - key: The key of the workspace to make.
    ///   - name: Its name; nil: the daemon names it.
    public init(key: WorkspaceKey, name: String?) {
        self.key = key
        self.name = name
    }

    /// `request` asking for this workspace too, when it is a keyed first terminal of ``key``; else `request`.
    /// Asked of Rust (`workspace_creation_new_terminal_workspace`, cmux-tui/crates/cmux-app-workspace-creation
    /// `request.rs`): the fields it decides come back; the rest of `request` stays as it is.
    public func applied(to request: CreateTerminalRequest) -> CreateTerminalRequest {
        let asked = Fields(workspace: Ref(request.workspace), mutation: request.mutation.map { "\($0)" },
                           terminalId: request.terminalID.map { "\($0)" }, createWorkspace: request.createWorkspace,
                           workspaceName: request.workspaceName)
        guard let answer = WorkspaceCreationFFI.call("new_terminal_workspace",
                                                     Request(workspace: Workspace(key: key.rawValue, name: name), request: asked),
                                                     as: Fields.self),
              answer.createWorkspace == true else { return request } // no answer: as it is (a separate create-workspace)
        var request = request
        request.createWorkspace = true
        request.workspaceName = answer.workspaceName
        return request
    }

    private nonisolated struct Workspace: Encodable { var key: String; var name: String? }

    /// `CreateTerminalRequest.workspace` as the op takes it: `{"key": ...}` or `{"handle": n}`.
    private nonisolated struct Ref: Codable {
        var key: String?
        var handle: UInt64?

        init(_ ref: WorkspaceRef) {
            switch ref {
            case .key(let key): self.key = key.rawValue
            case .handle(let handle): self.handle = handle.rawValue
            }
        }
    }

    /// The fields of a `create-terminal` the rule reads and decides.
    private nonisolated struct Fields: Codable {
        var workspace: Ref
        var mutation: String?
        var terminalId: String?
        var createWorkspace: Bool?
        var workspaceName: String?
    }

    private nonisolated struct Request: Encodable { var workspace: Workspace; var request: Fields }
}
