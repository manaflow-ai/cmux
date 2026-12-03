public import Foundation

/// What an agent in a Cloud chat may make this Mac do with the cmux CLI (cmux#66086): the
/// one table of v2 operations a call from a Cloud machine may use, each scoped to the workspace
/// and tab that show that chat here. Everything else is refused, with a reason the agent reads.
///
/// The call comes from the Cloud machine (`agent-session-host-call-v1`, through that machine's
/// daemon and the chat's attachment), so it is a claim from a machine this Mac does not trust,
/// whatever it says (skills/cmux-socket-policy/references/remote-relay-authorization.md). This
/// policy runs here, on the Mac, and only ever acts on the chat's own place:
///
/// - Every selector (`workspace`, `screen`, `pane`, `tab`, `terminal`, `surface`, ...) must be
///   absent, `current` or `caller`; the app puts the chat's own ids in their place. An id or a
///   name of anything else is refused (`cloud_policy.other_object`).
/// - Only the fields the table names pass; any other field, and every command-bearing one, is
///   refused (`cloud_policy.bad_params`).
/// - Nothing on the list runs, types, opens or reads on this Mac, moves focus, or touches
///   settings, secrets, files, accounts or automations: those families are denied by name, so
///   their refusal says why, and anything not on the list is denied too.
public nonisolated struct CloudCallerPolicy: Sendable {
    public init() {}

    /// What an allowed call does, with its checked values. The executor maps each to one write
    /// on the chat's own workspace or tab.
    public enum Action: Sendable, Equatable {
        case renameWorkspace(String)
        case renameTab(String)
        case notify(title: String, body: String)
        case setStatus(key: String, text: String, icon: String?, color: String?)
        case clearStatus(key: String?)
        case setProgress(value: Double?, label: String?)
        case clearProgress
        case log(text: String, level: String?)
        /// `workspace.get` / `tab.get`: the chat's own workspace and tab, ids and names.
        case readPlace
    }

    public enum Verdict: Sendable, Equatable {
        case allow(Action)
        case deny(code: String, message: String)
    }

    /// Why a family of operations is never allowed from a Cloud machine.
    public enum Reason: String, Sendable, CaseIterable {
        case runsOnMac = "it would run a command or a program on this Mac"
        case typesOnMac = "it would type or click on this Mac"
        case opensOnMac = "it would open a page, file, tab or window on this Mac"
        case movesFocus = "it would move what the person looks at"
        case settings = "it would change this Mac's settings, keys or theme"
        case secrets = "it would read or change this Mac's secrets, credentials, browser data or history"
        case files = "it would read or write files or Git checkouts on this Mac"
        case automation = "it would start or change automations or Chiefs on this Mac"
        case agents = "it would start, message or steer other chats from this Mac"
        case cloud = "it would act on this Mac's Cloud account"
        case reads = "it would read this Mac's other workspaces, terminals or chats"
        case notListed = "it is not on the Cloud allowlist"
    }

    /// One allowed operation: what it does, the fields it may carry, and how they become an action.
    public struct Allowed: Sendable {
        public let does: String
        public let fields: Set<String>
        let action: @Sendable ([String: Any]) -> Action?
    }

    /// The allowlist: the only operations a Cloud chat's agent may use here, on its own place only.
    public let allowed: [String: Allowed] = [
        "workspace.rename": Allowed(does: "rename the workspace that shows this chat", fields: ["name"]) { params in
            CloudCallerPolicy.text(params["name"], max: 256).map(Action.renameWorkspace)
        },
        "tab.rename": Allowed(does: "rename this chat's tab", fields: ["name"]) { params in
            CloudCallerPolicy.text(params["name"], max: 256).map(Action.renameTab)
        },
        "notification.create": Allowed(does: "post a notification from this chat", fields: ["title", "body", "subtitle", "level", "desktop"]) { params in
            guard let title = CloudCallerPolicy.text(params["title"], max: 512, allowEmpty: false) else { return nil }
            let body = params["body"] == nil ? "" : CloudCallerPolicy.text(params["body"], max: 4096)
            return body.map { Action.notify(title: title, body: $0) }
        },
        "workspace_status.set": Allowed(does: "set a status line on this chat's workspace",
                                        fields: ["key", "text", "icon", "color"]) { params in
            guard let key = CloudCallerPolicy.text(params["key"], max: 64, allowEmpty: false), let line = CloudCallerPolicy.text(params["text"], max: 512) else { return nil }
            return .setStatus(key: key, text: line, icon: CloudCallerPolicy.optionalText(params["icon"], max: 64), color: CloudCallerPolicy.optionalText(params["color"], max: 32))
        },
        "workspace_status.clear": Allowed(does: "clear a status line of this chat's workspace", fields: ["key"]) { params in
            params["key"] == nil ? .clearStatus(key: nil) : CloudCallerPolicy.text(params["key"], max: 64, allowEmpty: false).map { .clearStatus(key: $0) }
        },
        "workspace_progress.set": Allowed(does: "show progress on this chat's workspace", fields: ["value", "label"]) { params in
            let value: Double?
            switch params["value"] {
            case nil, is NSNull: value = nil
            case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID() && (0...1).contains(number.doubleValue):
                value = number.doubleValue
            default: return nil
            }
            return .setProgress(value: value, label: CloudCallerPolicy.optionalText(params["label"], max: 256))
        },
        "workspace_progress.clear": Allowed(does: "clear the progress of this chat's workspace", fields: []) { _ in .clearProgress },
        "workspace_log.append": Allowed(does: "add a log line to this chat's workspace", fields: ["text", "level"]) { params in
            guard let line = CloudCallerPolicy.text(params["text"], max: 4096, allowEmpty: false) else { return nil }
            let level = CloudCallerPolicy.optionalText(params["level"], max: 16)
            guard level.map({ ["info", "progress", "success", "warning", "error"].contains($0) }) ?? true else { return nil }
            return .log(text: line, level: level)
        },
        "workspace.get": Allowed(does: "read this chat's workspace (id and name)", fields: []) { _ in .readPlace },
        "tab.get": Allowed(does: "read this chat's tab (id and name)", fields: []) { _ in .readPlace },
    ]

    /// Families that are never allowed, by operation prefix, each with the reason its refusal
    /// names. The first match wins; an operation in none is still refused (``Reason/notListed``).
    public let deniedFamilies: [(prefix: String, reason: Reason)] = [
        ("terminal.input.", .typesOnMac), ("browser.input.", .typesOnMac), ("sidebar_view.input", .typesOnMac),
        ("pane.run", .runsOnMac), ("workspace.run", .runsOnMac), ("git.worktree.setup.run", .runsOnMac),
        ("cloud.runs.", .runsOnMac), ("credential.", .secrets), ("browser_import.", .secrets), ("history.", .secrets),
        ("tab.create_terminal", .runsOnMac), ("terminal.", .reads),
        ("workspace.open_url", .opensOnMac), ("browser.navigate", .opensOnMac), ("browser.", .opensOnMac),
        ("tab.create_browser", .opensOnMac), ("closed.reopen", .opensOnMac), ("saved_tab_group.reopen", .opensOnMac),
        ("session.open", .opensOnMac), ("stash.restore", .opensOnMac),
        ("workspace.focus", .movesFocus), ("tab.focus", .movesFocus), ("pane.focus", .movesFocus),
        ("screen.focus", .movesFocus), ("browser.activate", .movesFocus),
        ("settings.", .settings), ("keybindings.", .settings), ("theme.", .settings), ("language_packs.", .settings),
        ("session.reload_config", .settings), ("session.shutdown", .settings), ("session.terminal_defaults", .settings),
        ("git.", .files), ("project.", .files), ("diff.", .files), ("classic_import.", .files), ("conductor_import.", .files),
        ("cloud.artifacts.", .files),
        ("chief.", .automation), ("workflow", .automation),
        ("agent.", .agents), ("conversation.", .agents), ("chat.", .agents),
        ("cloud.", .cloud), ("pairing_request.", .cloud), ("origin.confirmation", .cloud), ("machine.", .cloud),
        ("client.", .reads), ("session.", .reads), ("workspace.list", .reads), ("tab.list", .reads),
        ("pane.list", .reads), ("screen.list", .reads), ("notification.list", .reads), ("frontend_projection.", .reads),
    ]

    /// Selector params a call may name only as the chat's own place.
    public let selectors: Set<String> = [
        "workspace", "screen", "pane", "tab", "terminal", "surface", "column", "window", "browser", "room",
    ]
    /// Params a call may always carry: its route on its own machine and its retry key.
    let routing: Set<String> = ["machine", "session", "idempotency_key"]

    /// The decision for one call from a Cloud chat: its action on the chat's own place, or why not.
    public func decide(operation: String, params: [String: Any]) -> Verdict {
        guard let rule = allowed[operation] else {
            let reason = deniedFamilies.first { operation.hasPrefix($0.prefix) }?.reason ?? .notListed
            return Self.deny("cloud_policy.denied", "`\(operation)` is not allowed from a Cloud chat: \(reason.rawValue). \(allowedSummary)")
        }
        for (key, value) in params.sorted(by: { $0.key < $1.key }) {
            if selectors.contains(key) || key.hasSuffix("_id") || key.hasSuffix("_ids") {
                guard let text = value as? String, text == "current" || text == "caller" else {
                    return Self.deny("cloud_policy.other_object",
                                "`\(operation)` from a Cloud chat acts only on that chat's own workspace and tab here; `\(key)` names another")
                }
                continue
            }
            if routing.contains(key) {
                guard let text = value as? String, text == "current" || key == "idempotency_key" else {
                    return Self.deny("cloud_policy.other_object", "`\(operation)` from a Cloud chat cannot route to another session or machine")
                }
                continue
            }
            guard rule.fields.contains(key) else {
                return Self.deny("cloud_policy.bad_params", "`\(operation)` from a Cloud chat does not take `\(key)`")
            }
        }
        guard let action = rule.action(params) else {
            return Self.deny("cloud_policy.bad_params", "`\(operation)` from a Cloud chat needs \(rule.fields.sorted().joined(separator: ", ")) as text within limits")
        }
        return .allow(action)
    }

    /// What a refusal lists as allowed.
    public var allowedSummary: String {
        "A Cloud chat may: " + allowed.keys.sorted().joined(separator: ", ") + " (its own workspace and tab only)."
    }

    static func deny(_ code: String, _ message: String) -> Verdict { .deny(code: code, message: message) }

    /// A string with no control characters but tab and newline, at most `max` scalars.
    static func text(_ value: Any?, max: Int, allowEmpty: Bool = true) -> String? {
        guard let text = value as? String, text.unicodeScalars.count <= max, allowEmpty || !text.isEmpty,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" })
        else { return nil }
        return text
    }

    static func optionalText(_ value: Any?, max: Int) -> String? {
        value == nil || value is NSNull ? nil : text(value, max: max)
    }
}
