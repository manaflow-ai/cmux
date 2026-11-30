public import Foundation

/// Effective chat discovery preferences, with user and administrator roots kept distinct, and the
/// effective `agents.defaultPermissionMode`, `sessions.allowFullAccess` and `agents.promptSuggestions`:
/// the daemon reads only the settings file, so a value MDM or the team policy forces reaches it only
/// here (`cmux-tui/crates/acpmux/src/hub/start_mode_state.rs`).
public nonisolated struct ChatSettings: Sendable, Equatable {
    public let enabled: Bool
    public let discovery: Bool
    public let roots: [String]
    public let managedRoots: [String]
    /// `agents.chats.sessionRecap`: a Claude chat the person comes back to after 5+ minutes away
    /// shows a recap (`cmux-tui/crates/acpmux/src/hub/away_recap.rs`).
    public let sessionRecap: Bool
    /// `agents.chats.terminalChatWritable`: a chat Toggle Terminal and Chat hands to a cmux terminal keeps its
    /// composer, and what it sends goes into that terminal's harness (`cmux-tui/crates/acpmux/src/hub/bridge.rs`).
    /// Off (the default), the chat is a View Only watch. acpmux decides; the pane only reads its tags.
    public let terminalChatWritable: Bool
    /// The effective permission mode for new chats, or nil when no layer sets one (`""` when a
    /// forced value is not a string).
    public let permissionMode: String?
    /// Whether MDM or the team policy forces `permissionMode`; then it beats the file and every pick.
    public let permissionModeManaged: Bool
    /// The `sessions.allowFullAccess` MDM or the team policy forces (`false` for a forced value that is
    /// not `true`), nil when nothing forces it. acpmux takes a forced off as an upper bound the user
    /// cannot override; a forced on adds nothing; nil changes nothing (claude-sr2, 2026-10-25).
    public let fullAccessManaged: Bool?
    /// The `agents.promptSuggestions` MDM or the team policy forces (`false` for a forced value that is
    /// not a boolean), nil when nothing forces it. acpmux takes a forced value over the settings file at
    /// each Claude or Codex start (`cmux-tui/crates/acpmux/src/claude_stdio/prompt_suggestions.rs`).
    public let promptSuggestionsManaged: Bool?
    /// The `sessions.sandbox` MDM or the team policy forces (`false` for a forced value that is not
    /// `true`), nil when nothing forces it. acpmux takes only a forced on: the policy can turn the
    /// local agent sandbox on, never off (`cmux-tui/crates/acpmux/src/local_sandbox.rs`).
    public let sandboxManaged: Bool?
    /// `sessions.lockdown` with its allowlists `sessions.lockdownHarnesses` and `sessions.lockdownModels`
    /// (the Settings text, comma separated), effective across the file, the team policy and MDM. acpmux
    /// parses the lists and refuses any other agent or model (`cmux-tui/crates/acpmux/src/lockdown.rs`);
    /// the app turns Cloud and computer use off itself (``ManagedPreferences/lockdownFeatures``).
    public let lockdown: Bool
    public let lockdownHarnesses: String
    public let lockdownModels: String

    // Paths and defaults: schemas/settings/source/chats.json (SettingsSchema+Chats.generated.swift).
    public static let booleanKeys = [enabledPath, discoveryPath, sessionRecapPath, terminalChatWritablePath].map { $0.joined(separator: ".") }
    public static let keys = Set(booleanKeys + [rootsPath.joined(separator: ".")])

    /// Builds the daemon payload from the effective switches and each roots layer. Refused roots
    /// remain visible in Settings but never reach the daemon.
    public init(effective: JSONValue, file: JSONValue, managedRoots: [String], managedKeys: [String: ManagedSource] = [:],
                validator: ChatRootValidator = .init()) {
        enabled = effective.value(at: Self.enabledPath)?.boolValue ?? Self.enabledDefault
        discovery = effective.value(at: Self.discoveryPath)?.boolValue ?? Self.discoveryDefault
        sessionRecap = effective.value(at: Self.sessionRecapPath)?.boolValue ?? Self.sessionRecapDefault
        terminalChatWritable = effective.value(at: Self.terminalChatWritablePath)?.boolValue
            ?? Self.terminalChatWritableDefault
        roots = Self.strings(file.value(at: Self.rootsPath)).filter { validator.refusal($0) == nil }
        self.managedRoots = Self.unique(managedRoots).filter { validator.refusal($0) == nil }
        let modePath = AgentDefaultsSettingsSchema.permissionModePath
        permissionModeManaged = managedKeys[modePath.joined(separator: ".")] != nil
        // A forced value that is not a string goes out as one the daemon does not know (`""`), which
        // it treats as the harness's own mode; dropping it would let the file or a pick choose.
        let mode = effective.value(at: modePath)?.stringValue
        permissionMode = permissionModeManaged ? (mode ?? "") : mode
        let fullAccessPath = SessionSettings.allowFullAccessPath
        fullAccessManaged = managedKeys[fullAccessPath.joined(separator: ".")] == nil
            ? nil : effective.value(at: fullAccessPath)?.boolValue == true
        let suggestionsPath = SessionSettings.claudePromptSuggestionsPath
        promptSuggestionsManaged = managedKeys[suggestionsPath.joined(separator: ".")] == nil
            ? nil : effective.value(at: suggestionsPath)?.boolValue ?? false
        let sandboxPath = SessionSettings.sandboxPath
        sandboxManaged = managedKeys[sandboxPath.joined(separator: ".")] == nil
            ? nil : effective.value(at: sandboxPath)?.boolValue == true
        lockdown = ManagedPreferences.lockdownOn(effective)
        lockdownHarnesses = effective.value(at: SessionSettings.lockdownHarnessesPath)?.stringValue
            ?? SessionSettings.lockdownHarnessesDefault
        lockdownModels = effective.value(at: SessionSettings.lockdownModelsPath)?.stringValue
            ?? SessionSettings.lockdownModelsDefault
    }

    /// `_acpmux/chat_settings` params. The daemon persists this device-local projection.
    public var params: JSONValue {
        ["enabled": .bool(enabled), "discovery": .bool(discovery),
         "roots": .array(roots.map(JSONValue.string)), "managedRoots": .array(managedRoots.map(JSONValue.string)),
         "permissionMode": permissionMode.map(JSONValue.string) ?? .null, "permissionModeManaged": .bool(permissionModeManaged),
         "allowFullAccess": fullAccessManaged.map(JSONValue.bool) ?? .null, "allowFullAccessManaged": .bool(fullAccessManaged != nil),
         "sessionRecap": .bool(sessionRecap),
         "terminalChatWritable": .bool(terminalChatWritable),
         "promptSuggestions": promptSuggestionsManaged.map(JSONValue.bool) ?? .null,
         "promptSuggestionsManaged": .bool(promptSuggestionsManaged != nil),
         "sandbox": sandboxManaged.map(JSONValue.bool) ?? .null, "sandboxManaged": .bool(sandboxManaged != nil),
         "lockdown": lockdown ? ["harnesses": .string(lockdownHarnesses), "models": .string(lockdownModels)] : .null]
    }

    /// Initialize followed by one request, each terminated by a newline.
    public var request: Data {
        let initialize: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "cmux-next-chat-settings", "version": "1"], "clientCapabilities": .object([:])]]
        let update: JSONValue = ["jsonrpc": "2.0", "id": 2, "method": "_acpmux/chat_settings", "params": params]
        return Data((initialize.compactText + "\n" + update.compactText + "\n").utf8)
    }

    static func strings(_ value: JSONValue?) -> [String] { unique(value?.arrayValue?.compactMap(\.stringValue) ?? []) }
    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
