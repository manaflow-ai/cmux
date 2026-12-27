public import CmuxNextSettings
public import Foundation

/// Effective permission and reasoning-effort defaults read synchronously from Settings for frame-0 New Tab hydration.
public nonisolated struct AgentPaneNewTabStartDefaults: Codable, Sendable, Equatable {
    /// Effective `agents.defaultPermissionMode` (`"fullAccess"`, `"ask"`, `"standard"`, ...).
    public var permissionMode: String?
    /// `false` when `sessions.allowFullAccess` is turned off or managed off.
    public var allowsFullAccess: Bool?
    /// Explicit per-family effort defaults from `agents.defaults.<family>.effort` (omitting `"auto"`).
    public var efforts: [String: String]?

    public init(permissionMode: String? = nil, allowsFullAccess: Bool? = nil, efforts: [String: String]? = nil) {
        self.permissionMode = permissionMode
        self.allowsFullAccess = allowsFullAccess
        self.efforts = efforts
    }

    public init?(chat: ChatSettings, snapshot: CmuxConfigSnapshot) {
        let permissionMode = chat.permissionMode.flatMap { $0.isEmpty ? nil : $0 }
        let allowsFullAccess: Bool? = (chat.fullAccessManaged ?? snapshot.sessions.allowsFullAccess) ? nil : false
        var efforts: [String: String] = [:]
        for family in ["claude", "codex"] {
            if let value = snapshot.root.value(at: ["agents", "defaults", family, "effort"])?.stringValue,
               !value.isEmpty, value != "auto" {
                efforts[family] = value
            }
        }
        let nonEmptyEfforts = efforts.isEmpty ? nil : efforts
        guard permissionMode != nil || allowsFullAccess != nil || nonEmptyEfforts != nil else { return nil }
        self.init(permissionMode: permissionMode, allowsFullAccess: allowsFullAccess, efforts: nonEmptyEfforts)
    }
}

extension AgentPaneNewTab {
    /// The page with the person's known permission and reasoning-effort defaults from Settings.
    public func withStartDefaults(_ defaults: AgentPaneNewTabStartDefaults?) -> AgentPaneNewTab {
        var page = self
        page.startDefaults = defaults
        return page
    }

    /// Reads the person's known permission and effort defaults synchronously from in-memory Settings.
    @MainActor public func withStartDefaults(from settings: SettingsController?) -> AgentPaneNewTab {
        guard let settings else { return self }
        return withStartDefaults(AgentPaneNewTabStartDefaults(chat: settings.chatSettings, snapshot: settings.snapshot))
    }
}
