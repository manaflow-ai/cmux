import CmuxNextAccounts
import CmuxNextPageContract
import Foundation
import Testing

/// Settings > Accounts' GitHub list joins the App's installations and gh's logins by identity
/// (GitHubConnections+Identities.swift): one row per login, never one per source.
@Suite struct GitHubIdentitiesTests {
    private func cli(_ login: String, signedIn: Bool = true, isDefault: Bool = false) -> JSONValue {
        ["id": .string("github:\(login)"), "family": "github", "name": .string(login),
         "signedIn": .bool(signedIn), "default": .bool(isDefault), "builtin": false]
    }

    private func app(_ account: String, id: String, active: Bool = true) -> JSONValue {
        ["id": .string(id), "account": .string(account), "status": active ? "Connected" : "Pending",
         "active": .bool(active), "canDisconnect": true, "canReconfigure": .bool(active), "permissions": .array([])]
    }

    @Test func theSameLoginFromTheAppAndGhIsOneIdentity() {
        let rows = GitHubConnections.identities(
            connections: [app("AustinYWang", id: "conn-1")],
            cli: [cli("austinywang", isDefault: true), cli("austinpower1258")])
        #expect(rows.count == 2)
        #expect(rows[0]["id"] == "github.com/austinywang")
        #expect(rows[0]["login"] == "austinywang")
        #expect(rows[0]["default"] == true)
        #expect(rows[0]["cli"]?["id"] == "github:austinywang")
        #expect(rows[0]["app"]?["id"] == "conn-1")
        #expect(rows[1]["app"] == .null)
        #expect(rows[1]["default"] == false)
    }

    @Test func anAppOnlyAccountComesAfterGhsLogins() {
        let rows = GitHubConnections.identities(connections: [app("manaflow-ai", id: "org")], cli: [cli("octocat", isDefault: true)])
        #expect(rows.map { $0["login"]?.stringValue } == ["octocat", "manaflow-ai"])
        #expect(rows[1]["cli"] == .null)
        #expect(rows[1]["default"] == false)
    }

    @Test func anActiveInstallationWinsOverAPendingOneForTheSameAccount() {
        let rows = GitHubConnections.identities(
            connections: [app("octocat", id: "pending", active: false), app("OctoCat", id: "active")], cli: [])
        #expect(rows.count == 1)
        #expect(rows[0]["app"]?["id"] == "active")
    }

    @Test func aSignedOutDefaultIsNotTheDefault() {
        let rows = GitHubConnections.identities(connections: [], cli: [cli("octocat", signedIn: false, isDefault: true)])
        #expect(rows[0]["default"] == false)
    }

    @Test func noAccountsIsAnEmptyList() {
        #expect(GitHubConnections.identities(connections: [], cli: []).isEmpty)
        #expect(GitHubConnections.identityKey("  ") == nil)
        #expect(GitHubConnections.identityKey("OctoCat") == "github.com/octocat")
    }
}
