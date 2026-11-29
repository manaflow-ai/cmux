import Foundation

/// A workspace's status lines, progress and log (`workspace_status.*`, `workspace_progress.*`,
/// `workspace_log.*`, cmux-tui/spec/resource-operations-v2.json), written for a Cloud chat's
/// allowed CLI calls (`CloudCallerPolicy`, cmux#66086) on the workspace that shows the chat.
extension StateResourceClient {
    public func setWorkspaceStatus(_ workspace: ResourceID, key: String, text: String, icon: String? = nil,
                                   color: String? = nil) async throws {
        var params: [String: JSONValue] = ["workspace": .string(workspace.rawValue), "key": .string(key), "text": .string(text)]
        if let icon { params["icon"] = .string(icon) }
        if let color { params["color"] = .string(color) }
        try await stateMutation("workspace_status.set", params)
    }

    /// Clears the status line `key`, or every line when nil.
    public func clearWorkspaceStatus(_ workspace: ResourceID, key: String?) async throws {
        var params: [String: JSONValue] = ["workspace": .string(workspace.rawValue)]
        if let key { params["key"] = .string(key) }
        try await stateMutation("workspace_status.clear", params)
    }

    /// `value` 0...1, nil while indeterminate.
    public func setWorkspaceProgress(_ workspace: ResourceID, value: Double?, label: String? = nil) async throws {
        var params: [String: JSONValue] = ["workspace": .string(workspace.rawValue), "value": value.map(JSONValue.number) ?? .null]
        if let label { params["label"] = .string(label) }
        try await stateMutation("workspace_progress.set", params)
    }

    public func clearWorkspaceProgress(_ workspace: ResourceID) async throws {
        try await stateMutation("workspace_progress.clear", ["workspace": .string(workspace.rawValue)])
    }

    /// `level`: `info` (nil), `progress`, `success`, `warning` or `error`.
    public func appendWorkspaceLog(_ workspace: ResourceID, text: String, level: String? = nil) async throws {
        var params: [String: JSONValue] = ["workspace": .string(workspace.rawValue), "text": .string(text)]
        if let level { params["level"] = .string(level) }
        try await stateMutation("workspace_log.append", params)
    }
}
