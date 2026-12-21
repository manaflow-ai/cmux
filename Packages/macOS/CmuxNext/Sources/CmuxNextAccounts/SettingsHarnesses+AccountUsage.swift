import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// Settings > Agents > Harnesses: each account's 5-hour and weekly usage at rest (Leo, 2026-11-05:
/// "i meant can you do all of htem", the accounts list's "show 5-hour and weekly usage per account
/// at rest"). Read when the page refreshes, never on a timer: one `_acpmux/account/usage` per
/// signed-in Codex or Claude account, all at once. A Claude account answers the newest limits
/// its chats saved (Claude Code reports them only during a turn), so it starts nothing.
extension SettingsHarnesses {
    /// The accounts whose usage the page asks for: signed-in Codex, Claude and Antigravity logins.
    /// An API-key account has no plan limits, and acpmux refuses a usage read for one.
    nonisolated static func usageAccounts(_ accounts: [SettingsProviderAccount]) -> [String] {
        accounts.filter { ["codex", "claude", "antigravity"].contains($0.family) && $0.signedIn && !$0.key }.map(\.id)
    }

    /// The usage reads beside the listed accounts for older daemons that do not list Antigravity's
    /// own login in `_acpmux/accounts` (acpmux runs `agy usage`; it answers `skipped` when agy is
    /// missing or signed out).
    nonisolated static let nativeUsageIds = ["antigravity-login"]

    /// Every account id whose usage a refresh asks for, without duplicating a native login already
    /// returned in `_acpmux/accounts` (or reading it when listed as signed out).
    nonisolated static func usageIds(_ accounts: [SettingsProviderAccount]) -> [String] {
        let listed = Set(accounts.map(\.id))
        return usageAccounts(accounts) + nativeUsageIds.filter { !listed.contains($0) }
    }

    /// How long one Keychain read for a Claude login may take.
    nonisolated static let keychainTimeout: Duration = .seconds(5)

    /// The text of a Claude login's Keychain item, read with `security` while Settings is open
    /// (acpmux never asks the keychain on its own, cx-hh0vu). It goes to acpmux for this one usage
    /// read and is never kept, logged or shown. Nil when there is no such item.
    @concurrent nonisolated static func keychainText(service: String) async -> String? {
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/security"),
                                     ["find-generic-password", "-s", service, "-w"], timeout: keychainTimeout)
        guard let result = try? await AsyncProcess().run(request), result.succeeded else { return nil }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The `usageLimits` of an `_acpmux/account/usage` reply; null when it read none (`skipped`, or
    /// Codex reported no plan limit).
    nonisolated static func usageLimits(_ data: Data) -> JSONValue {
        guard let limits = (try? JSONValue.parse(data))?["usageLimits"], limits["windows"]?.arrayValue != nil else {
            return .null
        }
        return limits
    }

    /// Reads every signed-in account's usage at once, but not one whose read is still running (the
    /// daemon caches an answer only once it has it). First the numbers acpmux kept from the last
    /// read (`keptOnly`, no process starts), so the page shows them at once; then each account's
    /// new numbers as its own read lands, never waiting for the slowest (Antigravity's `agy`, a
    /// Codex app-server). A read that fails (an older daemon, a Codex that did not answer) keeps
    /// what is shown for that account; the newest refresh drops accounts no longer listed.
    func readAccountUsage(_ environment: AcpmuxEnvironment, generation mine: Int) async {
        let ids = Self.usageIds(accounts ?? [])
        let start = ids.filter { !usageReading.contains($0) }
        usageReading.formUnion(start)
        let listed = Set(ids)
        let services = Dictionary((accounts ?? []).compactMap { a in a.keychainService.map { (a.id, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        let unshown = start.filter { accountUsage[$0] == nil }
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for id in unshown {
                group.addTask { [self] in
                    let data = try? await callAccounts(environment, .accountUsage, ["id": id, "keptOnly": true])
                    return (id, data.map(Self.usageLimits))
                }
            }
            for await (id, limits) in group {
                if let limits, limits != .null, accountUsage[id] == nil, listed.contains(id) { accountUsage[id] = limits }
            }
        }
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for id in start {
                let service = services[id]
                group.addTask { [self] in
                    var params: [String: any Sendable] = ["id": id]
                    if let service, let text = await Self.keychainText(service: service) {
                        params["claudeCredentials"] = text
                    }
                    let data = try? await callAccounts(environment, .accountUsage, params)
                    return (id, data.map(Self.usageLimits))
                }
            }
            // One read per account at a time, so a read that outlived its refresh is still the newest.
            for await (id, limits) in group {
                usageReading.remove(id)
                // A read with no numbers keeps the ones shown (the kept read above, or the last refresh).
                if let limits, limits != .null, listed.contains(id) { accountUsage[id] = limits }
            }
        }
        if mine == generation { accountUsage = accountUsage.filter { listed.contains($0.key) } }
    }
}
