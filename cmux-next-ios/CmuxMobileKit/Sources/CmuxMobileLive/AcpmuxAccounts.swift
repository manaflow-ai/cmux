import CmuxMobileAgentChat
import Foundation

extension AcpmuxSessionSource {
    /// A session list includes the daemon's family check for each route. Do not infer
    /// compatibility from a provider name or copy route configuration into chat history.
    static func parseAccounts(_ reply: JSONValue) -> [AgentAccountChoice] {
        guard let family = reply["family"]?.stringValue, !family.isEmpty,
              let rows = reply["routes"]?.arrayValue else { return [] }
        let active = reply["active"]?["routeId"]?.stringValue
        let overridden = reply["active"]?["scope"] == .string("chat")
        let login = reply["builtins"]?[family]
        var seen = Set<String>()
        var choices: [AgentAccountChoice] = []
        for row in rows {
            guard row["serves"] == .bool(true), let id = row["id"]?.stringValue,
                  !id.isEmpty, !["codex-login", "claude-login", "antigravity-login"].contains(id),
                  row["builtin"] != .bool(true), seen.insert(id).inserted else { continue }
            let enabled = row["enabled"] == .bool(true)
            guard enabled || active == id else { continue }
            let name = row["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            // Routers have no sign-in field. Subscription and API account rows do.
            let requiresLogin = ["direct-subscription", "direct-api-key", "claude-token", "chatgpt-plan",
                                 "grok-plan", "copilot-plan", "kimi-plan"].contains(row["kind"]?.stringValue ?? "")
            let signedIn = row["signedIn"].map { $0 == .bool(true) } ?? !requiresLogin
            choices.append(.init(id: id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                                 email: row["email"]?.stringValue, enabled: enabled,
                                 signedIn: signedIn, active: active == id))
        }
        // Only Codex provides an explicit built-in route in routes::find. Clearing
        // an override on any other provider can inherit a workspace, family or global route.
        if family == "codex", let login, case .bool(let signedIn)? = login["signedIn"] {
            choices.append(.init(id: "codex-login", name: String(localized: "mobile.live.account.codexLogin", defaultValue: "Codex login", bundle: .module),
                                 email: login["email"]?.stringValue, enabled: login["enabled"] == .bool(true),
                                 signedIn: signedIn, active: active == "codex-login" || active == nil))
        }
        if overridden || (active == nil && family != "codex" && !choices.isEmpty) {
            choices.append(.init(id: nil, name: String(localized: "mobile.live.account.macDefault", defaultValue: "Mac default", bundle: .module),
                                 email: active == nil ? login?["email"]?.stringValue : nil,
                                 active: !overridden))
        }
        // A lone active account offers no action. A lone alternate can still replace
        // a removed or otherwise unlisted route.
        return choices.count == 1 && choices[0].active ? [] : choices
    }

    /// Fallback inherited default route from `_acpmux/route/list` (`family` binding, else `global`),
    /// used when clearing a chat override ("Mac default") against an older daemon that does not
    /// return `error.data.targetRouteId` on `route.account_home_mismatch`.
    static func parseInheritedDefault(_ reply: JSONValue) -> String? {
        guard let family = reply["family"]?.stringValue, !family.isEmpty,
              let bindings = reply["bindings"] else { return nil }
        let candidate = bindings["families"]?[family]?.stringValue ?? bindings["global"]?.stringValue
        guard let candidate, !candidate.isEmpty,
              !["codex-login", "claude-login", "antigravity-login"].contains(candidate) else {
            return nil
        }
        return candidate
    }
}
