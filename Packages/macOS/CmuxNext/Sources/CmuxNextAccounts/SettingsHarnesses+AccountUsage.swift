import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// Settings > Models / Harnesses: each account's 5-hour and weekly usage at rest (Leo, 2026-11-05:
/// "i meant can you do all of htem", the accounts list's "show 5-hour and weekly usage per account
/// at rest"). Reads every signed-in Codex, Claude, and Antigravity account via `_acpmux/account/usage`
/// with batched kept-snapshot hydration, 60s freshness reuse (skipping redundant live/Keychain reads),
/// `usagePending` tracking for unshown accounts, and batched stale-while-revalidate background updates.
enum SettingsAccountUsage {
    /// How long a usage reading stays fresh before a non-recheck refresh asks the daemon again.
    nonisolated static let freshWindow: Duration = .seconds(60)

    /// Native login ids for older daemons that omit them from `_acpmux/accounts`.
    nonisolated static let nativeUsageIds = ["antigravity-login"]

    /// How long one Keychain read for a Claude login may take.
    nonisolated static let keychainTimeout: Duration = .seconds(5)

    /// Signed-in Codex, Claude and Antigravity logins (API keys have no plan limits).
    nonisolated static func usageAccounts(_ accounts: [SettingsProviderAccount]) -> [String] {
        accounts.filter { ["codex", "claude", "antigravity"].contains($0.family) && $0.signedIn && !$0.key }.map(\.id)
    }

    /// The text of a Claude login's Keychain item, read with `security` while Settings is open
    /// (acpmux never asks the keychain on its own, cx-hh0vu). Never kept, logged or shown.
    @concurrent nonisolated static func keychainText(service: String) async -> String? {
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/security"),
                                     ["find-generic-password", "-s", service, "-w"], timeout: keychainTimeout)
        guard let result = try? await AsyncProcess().run(request), result.succeeded else { return nil }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Parses an `_acpmux/account/usage` reply into its `usageLimits` (`.null` when none was read)
    /// and whether the daemon reports the kept snapshot is still within its fresh window.
    nonisolated static func usageReply(_ data: Data) -> (limits: JSONValue, fresh: Bool) {
        guard let parsed = try? JSONValue.parse(data),
              let limits = parsed["usageLimits"],
              limits["windows"]?.arrayValue != nil else {
            return (.null, false)
        }
        return (limits, parsed["fresh"]?.boolValue == true)
    }

    /// The `usageLimits` of an `_acpmux/account/usage` reply; null when it read none.
    nonisolated static func usageLimits(_ data: Data) -> JSONValue {
        usageReply(data).limits
    }

    @MainActor
    static func read(
        for harnesses: SettingsHarnesses,
        environment: AcpmuxEnvironment,
        generation mine: Int,
        recheck: Bool = false
    ) async {
        let rows = harnesses.accounts ?? []
        let ids = usageAccounts(rows) + nativeUsageIds.filter { id in !rows.contains { $0.id == id } }
        let listed = Set(ids)
        let now = ContinuousClock.now
        let start = ids.filter { id in
            guard !harnesses.usageReading.contains(id) else { return false }
            if !recheck, harnesses.accountUsage[id] != nil,
               let readAt = harnesses.usageReadAt[id],
               readAt.duration(to: now) < freshWindow {
                return false
            }
            return true
        }
        harnesses.usageReading.formUnion(start)
        let services = Dictionary((harnesses.accounts ?? []).compactMap { a in a.keychainService.map { (a.id, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        let unshown = start.filter { harnesses.accountUsage[$0] == nil }
        if !unshown.isEmpty {
            let nextPending = harnesses.usagePending.union(unshown)
            if nextPending != harnesses.usagePending { harnesses.usagePending = nextPending }
        }
        var freshFromKept: Set<String> = []
        if !unshown.isEmpty {
            var keptUpdates: [String: JSONValue] = [:]
            await withTaskGroup(of: (String, JSONValue?, Bool).self) { group in
                for id in unshown {
                    group.addTask {
                        let data = try? await harnesses.callAccounts(environment, .accountUsage, ["id": id, "keptOnly": true])
                        guard let data else { return (id, nil, false) }
                        let parsed = usageReply(data)
                        return (id, parsed.limits, parsed.fresh)
                    }
                }
                for await (id, limits, isFresh) in group {
                    if let limits, limits != .null, listed.contains(id) {
                        if harnesses.accountUsage[id] == nil { keptUpdates[id] = limits }
                        if isFresh && !recheck { freshFromKept.insert(id) }
                    }
                }
            }
            if !keptUpdates.isEmpty {
                var merged = harnesses.accountUsage
                for (id, limits) in keptUpdates where merged[id] == nil { merged[id] = limits }
                if merged != harnesses.accountUsage { harnesses.accountUsage = merged }
                let remainingPending = harnesses.usagePending.subtracting(keptUpdates.keys)
                if remainingPending != harnesses.usagePending { harnesses.usagePending = remainingPending }
            }
            for id in freshFromKept {
                harnesses.usageReading.remove(id)
                harnesses.usageReadAt[id] = .now
            }
        }
        let liveIds = start.filter { !freshFromKept.contains($0) }
        if !liveIds.isEmpty {
            let hadShown = Set(liveIds.filter { harnesses.accountUsage[$0] != nil })
            var backgroundUpdates: [String: JSONValue] = [:]
            await withTaskGroup(of: (String, JSONValue?).self) { group in
                for id in liveIds {
                    let service = services[id]
                    group.addTask {
                        var params: [String: any Sendable] = ["id": id]
                        if let service, let text = await keychainText(service: service) {
                            params["claudeCredentials"] = text
                        }
                        let data = try? await harnesses.callAccounts(environment, .accountUsage, params)
                        return (id, data.map(usageLimits))
                    }
                }
                // One read per account at a time, so a read that outlived its refresh is still the newest.
                for await (id, limits) in group {
                    harnesses.usageReading.remove(id)
                    if let limits, limits != .null { harnesses.usageReadAt[id] = .now }
                    if !hadShown.contains(id) {
                        if harnesses.usagePending.contains(id) { harnesses.usagePending.remove(id) }
                        // A read with no numbers keeps the ones shown (the kept read above, or the last refresh).
                        if let limits, limits != .null, listed.contains(id), harnesses.accountUsage[id] != limits {
                            harnesses.accountUsage[id] = limits
                        }
                    } else if let limits, limits != .null, listed.contains(id) {
                        backgroundUpdates[id] = limits
                    }
                }
            }
            if !backgroundUpdates.isEmpty {
                var merged = harnesses.accountUsage
                for (id, limits) in backgroundUpdates { merged[id] = limits }
                if merged != harnesses.accountUsage { harnesses.accountUsage = merged }
            }
        }
        let cleanedPending = harnesses.usagePending.subtracting(start)
        if cleanedPending != harnesses.usagePending { harnesses.usagePending = cleanedPending }
        if mine == harnesses.generation {
            let pruned = harnesses.accountUsage.filter { listed.contains($0.key) }
            if pruned != harnesses.accountUsage { harnesses.accountUsage = pruned }
            harnesses.usageReadAt = harnesses.usageReadAt.filter { listed.contains($0.key) }
            let prunedPending = harnesses.usagePending.filter { listed.contains($0) }
            if prunedPending != harnesses.usagePending { harnesses.usagePending = prunedPending }
        }
    }
}

extension SettingsHarnesses {
    nonisolated static var usageFreshWindow: Duration { SettingsAccountUsage.freshWindow }
    nonisolated static var nativeUsageIds: [String] { SettingsAccountUsage.nativeUsageIds }
    nonisolated static func usageAccounts(_ accounts: [SettingsProviderAccount]) -> [String] {
        SettingsAccountUsage.usageAccounts(accounts)
    }
    nonisolated static func usageLimits(_ data: Data) -> JSONValue {
        SettingsAccountUsage.usageLimits(data)
    }
    func readAccountUsage(_ environment: AcpmuxEnvironment, generation mine: Int, recheck: Bool = false) async {
        await SettingsAccountUsage.read(for: self, environment: environment, generation: mine, recheck: recheck)
    }
}
