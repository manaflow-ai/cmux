public import CmuxNextSettings
import Foundation

/// Settings > Accounts' GitHub list: one row per GitHub identity.
///
/// The page used to get GitHub twice, from two sources that never met: the cmux GitHub App's
/// installations (``GitHubConnections/pageState`` `connections`, keyed by connection id, named by the
/// installation's account) under `github`, and gh's logins (the daemon's `github:<login>` rows) under
/// `signInAccounts`. The card drew each list on its own, so one person showed as an App row and again as
/// a CLI row, beside a separate Connect GitHub row and a separate GitHub CLI row. Here the two are joined
/// once, by identity (github.com and the login, any case: GitHub logins are case-insensitive), and the
/// page draws `github.identities` as they come.
extension GitHubConnections {
    /// The identity key: the host and the login, lowercased (`github.com/octocat`). Nil for an empty login.
    public nonisolated static func identityKey(_ login: String?) -> String? {
        guard let login = login?.trimmingCharacters(in: .whitespacesAndNewlines), !login.isEmpty else { return nil }
        return "github.com/" + login.lowercased()
    }

    /// One row per identity, in gh's order and then the App's: `id` (the identity key), `login`, `default`
    /// (gh's active login, signed in), `cli` (gh's row as the page's AccountRowWire, or null) and `app` (the
    /// installation's page row, or null; an active installation wins over a pending one for the same account).
    /// `connections` are ``pageState`` rows; `cli` the daemon's GitHub sign-in rows.
    public nonisolated static func identities(connections: [JSONValue], cli: [JSONValue]) -> [JSONValue] {
        var order: [String] = []
        var rows: [String: (login: String, cli: JSONValue?, app: JSONValue?)] = [:]
        for row in cli {
            guard let login = row["name"]?.stringValue, let key = identityKey(login) else { continue }
            if rows[key] == nil { order.append(key); rows[key] = (login, nil, nil) }
            // gh lists a login once; a second spelling of it keeps the first, signed-in one if either is.
            if rows[key]?.cli == nil || (rows[key]?.cli?["signedIn"]?.boolValue != true && row["signedIn"]?.boolValue == true) {
                rows[key]?.cli = row
            }
        }
        for row in connections {
            guard let login = row["account"]?.stringValue, let key = identityKey(login) else { continue }
            if rows[key] == nil { order.append(key); rows[key] = (login, nil, nil) }
            let active = { (value: JSONValue?) in value?["active"]?.boolValue == true }
            if rows[key]?.app == nil || (!active(rows[key]?.app) && active(row)) { rows[key]?.app = row }
        }
        return order.compactMap { key in
            guard let row = rows[key] else { return nil }
            let isDefault = row.cli?["default"]?.boolValue == true && row.cli?["signedIn"]?.boolValue == true
            return .object([
                "id": .string(key), "login": .string(row.login), "default": .bool(isDefault),
                "cli": row.cli ?? .null, "app": row.app ?? .null,
            ])
        }
    }

    /// ``pageState`` with `identities` joined from it and gh's rows (`signInAccounts`, any family; GitHub's are kept).
    func pageState(joining signInAccounts: JSONValue?) -> JSONValue {
        guard case .object(var state) = pageState else { return pageState }
        let cli = (signInAccounts?.arrayValue ?? []).filter { $0["family"]?.stringValue == "github" }
        state["identities"] = .array(Self.identities(connections: state["connections"]?.arrayValue ?? [], cli: cli))
        return .object(state)
    }
}
