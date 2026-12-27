public import CmuxNextPageContract
public import CmuxNextSettings
import Foundation

/// Which calls of the React App Store page (`cmux.apps.*`, react-pages.md 3.3) pass a native sheet
/// before they reach the owner, and what the sheet says (coordinator Q4: page JS cannot prove a
/// gesture, so the sheet makes the call the user's own). Update, Remove, `set` (turn on or off, the
/// sandbox), allowing a scope, a new credential for an app's external server
/// (`cmux.apps.server.credential`), and an install from outside the page or with more than its required
/// scopes ask. Reads, Hide/Show (`cmux.apps.hidden.set`), revoking a scope
/// (`cmux.apps.grant.revoke`) and a page install of an app whose card grants no more than the tier
/// defaults (the listing's `one_click`) need only the person's gesture (page-router.json `gesture`); Open is the host action `app.open`. In CmuxNextPages (not the app target) so every
/// host shares one sheet table.
public nonisolated struct AppsPageConfirmations {
    public init() {}

    /// Whether `op` may need a sheet, so the caller reads the listing (`cmux.apps.catalog.get`) first.
    public func needsDetail(_ op: String, params: JSONValue = .null, fromPage: Bool = false) -> Bool {
        if op == "cmux.apps.install", confirmation(op: op, params: params, detail: nil, fromPage: fromPage) == nil { return false }
        return ["cmux.apps.install", "cmux.apps.update", "cmux.apps.uninstall", "cmux.apps.grant.set", "cmux.apps.set",
                "cmux.apps.server.credential"].contains(op)
    }

    /// The sheet for `op` with `params`, or nil when the call needs none. `detail` is the
    /// listing (`name`, `scopes: [{scope, reason, risk, optional, granted_on_install}]`); the install
    /// and update sheets list only the rows the install grants. Without it the sheet names
    /// the app id.
    ///
    /// A page install with no sheet goes out without the page's `scopes_digest`: only the sheet binds
    /// one, so the daemon grants the tier defaults, all one click may grant (the listing's `one_click`),
    /// even when the manifest changed after the host read the listing.
    public func unconfirmed(_ op: String, params: JSONValue) -> JSONValue {
        guard op == "cmux.apps.install", case .object(var fields) = params else { return params }
        fields["scopes_digest"] = nil
        return .object(fields)
    }

    /// `fromPage` is the App Store page, where the person's Install click is the consent (Leo,
    /// 2026-11-16: "if i click install it means it works") only for an app whose card grants
    /// nothing past the tier defaults (the listing's `one_click`, the daemon's rule): that install
    /// gets no sheet and goes out on the click's gesture (page-router.json `gesture`). No grant
    /// without disclosure (Lawrence, 2026-12-03): an app that asks for more (a write scope, a
    /// network host), a listing without the mark or none read, an install that allows the
    /// optional scopes or deploys a server all get the sheet, and so does every install from the
    /// CLI, the palette or MCP, which have no click of the person's to stand on.
    public func confirmation(op: String, params: JSONValue, detail: JSONValue?, fromPage: Bool = false) -> PageConfirmation? {
        let app = params["app"]?.stringValue ?? ""
        let name = detail?["name"]?.stringValue ?? app
        let scopes = (detail?["scopes"]?.arrayValue ?? []).compactMap(Scope.init)
        // What the install grants (the daemon's `granted_on_install`): the card names no more.
        let granted = scopes.filter(\.grantedOnInstall)
        switch op {
        case "cmux.apps.install":
            let optional = params["grant_optional"]?.boolValue ?? false
            if fromPage, !optional, params["deploy"] == nil, detail?["one_click"]?.boolValue == true { return nil }
            return PageConfirmation(kind: .install, name: name, scopes: granted.filter { optional || !$0.optional }.map(\.sheet),
                                    detail: sourceLine(detail), deployTarget: params["deploy"]?["target"]?.stringValue,
                                    bind: bound(detail))
        case "cmux.apps.update":
            return PageConfirmation(kind: .update, name: name, scopes: granted.filter { !$0.optional }.map(\.sheet), detail: sourceLine(detail))
        case "cmux.apps.uninstall":
            return PageConfirmation(kind: .uninstall, name: name)
        case "cmux.apps.set":
            // The daemon takes `set` only with this sheet's confirmation (page-router.json `confirm`).
            // The sheet names one change, so a call that changes more than one field gets no sheet
            // (the daemon then refuses it): an approval never covers a change the sheet did not name.
            let fields = ["enabled", "sandboxed", "hidden"].filter { params[$0] != nil }
            guard fields.count == 1 else { return nil }
            let title = if let sandboxed = params["sandboxed"]?.boolValue {
                sandboxed ? String(format: PageStrings.sandboxOn, name) : String(format: PageStrings.sandboxOff, name)
            } else if let enabled = params["enabled"]?.boolValue {
                String(format: enabled ? PageStrings.enable : PageStrings.disable, name)
            } else {
                String(format: PageStrings.change, name)
            }
            return PageConfirmation(kind: .custom, name: title)
        case "cmux.apps.grant.set":
            guard params["granted"]?.boolValue == true, let wanted = params["scope"]?.stringValue else { return nil }
            let row = scopes.first { $0.sheet.scope == wanted }?.sheet
                ?? PageConfirmation.Scope(scope: wanted, reason: "", risk: "standard")
            return PageConfirmation(kind: .grant, name: name, scopes: [row])
        case "cmux.apps.server.credential":
            // A process the person starts connects with it and answers the app's commands; a new
            // credential ends the server attached with the old one (server_external.rs).
            return PageConfirmation(kind: .custom, name: String(format: PageStrings.serverCredential, name),
                                    detail: PageStrings.serverCredentialDetail)
        default:
            return nil
        }
    }

    /// What the approved install carries from the card, so what installs is what the person saw:
    /// a git-sourced card's `commit` (the repository's branch may move since), and the listing's
    /// `scopes_digest` (the daemon refuses the install if the app asks for other scopes by then; a
    /// local app's manifest is the maker's file and may change after the card).
    private func bound(_ detail: JSONValue?) -> [String: String] {
        var bind: [String: String] = [:]
        if detail?["repository"]?.stringValue?.isEmpty == false,
           let commit = detail?["commit"]?.stringValue, !commit.isEmpty {
            bind["commit"] = commit
        }
        if let digest = detail?["scopes_digest"]?.stringValue, !digest.isEmpty {
            bind["scopes_digest"] = digest
        }
        return bind
    }

    private struct Scope {
        let sheet: PageConfirmation.Scope
        let optional: Bool
        /// The install grants it; a daemon from before the mark sends none: listed as before.
        let grantedOnInstall: Bool

        init?(_ value: JSONValue) {
            guard let scope = value["scope"]?.stringValue else { return nil }
            sheet = PageConfirmation.Scope(scope: scope, reason: value["reason"]?.stringValue ?? "",
                                           risk: value["risk"]?.stringValue ?? "standard")
            optional = value["optional"]?.boolValue ?? false
            grantedOnInstall = value["granted_on_install"]?.boolValue ?? true
        }
    }
}
