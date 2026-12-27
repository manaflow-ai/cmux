import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// Settings > Agents > Harnesses: each account's 5-hour and weekly usage at rest (Leo, 2026-11-05:
/// "i meant can you do all of htem", the accounts list's "show 5-hour and weekly usage per account
/// at rest"). Read when the page refreshes, never on a timer: one `_acpmux/account/usage` per
/// signed-in Codex, Claude or Antigravity account, all at once. A Claude account answers the newest limits
/// its chats saved (Claude Code reports them only during a turn), so it starts nothing.
extension SettingsHarnesses {
    /// Signed-in Codex, Claude and Antigravity logins (API keys have no plan limits), plus any
    /// native login an older daemon did not list in `_acpmux/accounts`.
    nonisolated static func usageAccounts(_ accounts: [SettingsProviderAccount]) -> [String] {
        accounts.filter { ["codex", "claude", "antigravity"].contains($0.family) && $0.signedIn && !$0.key }.map(\.id)
    }

    /// Native login ids for older daemons that omit them from `_acpmux/accounts`.
    nonisolated static let nativeUsageIds = ["antigravity-login"]

    /// How long a usage reading stays fresh before a non-recheck refresh asks the daemon again.
    nonisolated static let usageFreshWindow: Duration = .seconds(60)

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

    /// The `usageLimits` of an `_acpmux/account/usage` reply; null when it read none (`skipped`, or
    /// Codex reported no plan limit).
    nonisolated static func usageLimits(_ data: Data) -> JSONValue {
        usageReply(data).limits
    }

    /// Reads every signed-in account's usage concurrently, skipping accounts already in flight or
    /// freshly read within ``usageFreshWindow`` (unless `recheck` is set). First fetches all kept
    /// snapshots (`keptOnly`) and commits them in one batched state write; accounts whose kept
    /// snapshot is already fresh skip the live read and Keychain lookup completely. Remaining
    /// accounts refresh in parallel: unshown accounts paint as each resolves while stale-while-
    /// revalidate refreshes for already-shown accounts commit together in one write (0 writes when
    /// unchanged).
    func readAccountUsage(_ environment: AcpmuxEnvironment, generation mine: Int, recheck: Bool = false) async {
        let rows = accounts ?? []
        let ids = Self.usageAccounts(rows) + Self.nativeUsageIds.filter { id in !rows.contains { $0.id == id } }
        let listed = Set(ids)
        let now = ContinuousClock.now
        let start = ids.filter { id in
            guard !usageReading.contains(id) else { return false }
            if !recheck, accountUsage[id] != nil,
               let readAt = usageReadAt[id],
               readAt.duration(to: now) < Self.usageFreshWindow {
                return false
            }
            return true
        }
        usageReading.formUnion(start)
        let services = Dictionary((accounts ?? []).compactMap { a in a.keychainService.map { (a.id, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        let unshown = start.filter { accountUsage[$0] == nil }
        if !unshown.isEmpty {
            let nextPending = usagePending.union(unshown)
            if nextPending != usagePending { usagePending = nextPending }
        }
        var freshFromKept: Set<String> = []
        if !unshown.isEmpty {
            var keptUpdates: [String: JSONValue] = [:]
            await withTaskGroup(of: (String, JSONValue?, Bool).self) { group in
                for id in unshown {
                    group.addTask { [self] in
                        let data = try? await callAccounts(environment, .accountUsage, ["id": id, "keptOnly": true])
                        guard let data else { return (id, nil, false) }
                        let parsed = Self.usageReply(data)
                        return (id, parsed.limits, parsed.fresh)
                    }
                }
                for await (id, limits, isFresh) in group {
                    if let limits, limits != .null, listed.contains(id) {
                        if accountUsage[id] == nil { keptUpdates[id] = limits }
                        if isFresh && !recheck { freshFromKept.insert(id) }
                    }
                }
            }
            if !keptUpdates.isEmpty {
                var merged = accountUsage
                for (id, limits) in keptUpdates where merged[id] == nil { merged[id] = limits }
                if merged != accountUsage { accountUsage = merged }
                let remainingPending = usagePending.subtracting(keptUpdates.keys)
                if remainingPending != usagePending { usagePending = remainingPending }
            }
            for id in freshFromKept {
                usageReading.remove(id)
                usageReadAt[id] = .now
            }
        }
        let liveIds = start.filter { !freshFromKept.contains($0) }
        if !liveIds.isEmpty {
            let hadShown = Set(liveIds.filter { accountUsage[$0] != nil })
            var backgroundUpdates: [String: JSONValue] = [:]
            await withTaskGroup(of: (String, JSONValue?).self) { group in
                for id in liveIds {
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
                    if let limits, limits != .null { usageReadAt[id] = .now }
                    if !hadShown.contains(id) {
                        if usagePending.contains(id) { usagePending.remove(id) }
                        // A read with no numbers keeps the ones shown (the kept read above, or the last refresh).
                        if let limits, limits != .null, listed.contains(id), accountUsage[id] != limits {
                            accountUsage[id] = limits
                        }
                    } else if let limits, limits != .null, listed.contains(id) {
                        backgroundUpdates[id] = limits
                    }
                }
            }
            if !backgroundUpdates.isEmpty {
                var merged = accountUsage
                for (id, limits) in backgroundUpdates { merged[id] = limits }
                if merged != accountUsage { accountUsage = merged }
            }
        }
        let cleanedPending = usagePending.subtracting(start)
        if cleanedPending != usagePending { usagePending = cleanedPending }
        if mine == generation {
            let pruned = accountUsage.filter { listed.contains($0.key) }
            if pruned != accountUsage { accountUsage = pruned }
            usageReadAt = usageReadAt.filter { listed.contains($0.key) }
            let prunedPending = usagePending.filter { listed.contains($0) }
            if prunedPending != usagePending { usagePending = prunedPending }
        }
    }
}
