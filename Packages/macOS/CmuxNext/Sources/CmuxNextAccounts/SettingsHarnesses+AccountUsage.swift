import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// Settings > Models / Harnesses: each account's 5-hour and weekly usage at rest (Leo, 2026-11-05:
/// "i meant can you do all of htem", the accounts list's "show 5-hour and weekly usage per account
/// at rest"). Reads every signed-in Codex, Claude, and Antigravity account via `_acpmux/account/usage`
/// in one independent per-account pipeline (`keptOnly` -> live read), streaming each account's kept
/// snapshot and live refresh immediately as it lands without waiting on slow siblings, skipping
/// redundant live/Keychain reads within the 60s fresh window, and tracking `usagePending` for
/// unshown accounts so rows paint at final geometry.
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

    /// Parses an `_acpmux/account/usage` reply into its `usageLimits` (`.null` when none was read),
    /// whether the daemon reports a non-stale snapshot still within its fresh window (`fresh`), and
    /// whether the reply is a `stale` fallback after a failed live read.
    nonisolated static func usageReply(_ data: Data) -> (limits: JSONValue, fresh: Bool, stale: Bool) {
        guard let parsed = try? JSONValue.parse(data),
              let limits = parsed["usageLimits"],
              limits["windows"]?.arrayValue != nil else {
            return (.null, false, false)
        }
        let stale = parsed["stale"]?.boolValue == true
        return (limits, !stale && parsed["fresh"]?.boolValue == true, stale)
    }

    /// The `usageLimits` of an `_acpmux/account/usage` reply; null when it read none.
    nonisolated static func usageLimits(_ data: Data) -> JSONValue {
        usageReply(data).limits
    }

    /// Publishes an account's kept snapshot immediately; returns true when the daemon reports it is
    /// still within its fresh window so this refresh skips the live read without starting a new
    /// client-side freshness window.
    @MainActor
    private static func applyKept(
        for harnesses: SettingsHarnesses,
        id: String,
        limits: JSONValue,
        isFresh: Bool,
        recheck: Bool,
        listed: Set<String>
    ) -> Bool {
        guard limits != .null, listed.contains(id) else { return false }
        if harnesses.accountUsage[id] == nil || (isFresh && harnesses.accountUsage[id] != limits) { harnesses.accountUsage[id] = limits }
        if harnesses.usagePending.contains(id) { harnesses.usagePending.remove(id) }
        if isFresh && !recheck {
            harnesses.usageReading.remove(id)
            return true
        }
        return false
    }

    /// Publishes an account's live usage reading immediately, skipping no-op writes when unchanged.
    /// Only non-stale live replies stamp `usageReadAt` so stale fallbacks always revalidate next time.
    @MainActor
    private static func applyLive(
        for harnesses: SettingsHarnesses,
        id: String,
        limits: JSONValue?,
        stale: Bool,
        listed: Set<String>
    ) {
        harnesses.usageReading.remove(id)
        if harnesses.usagePending.contains(id) { harnesses.usagePending.remove(id) }
        if let limits, limits != .null, !stale { harnesses.usageReadAt[id] = .now }
        if let limits, limits != .null, listed.contains(id), harnesses.accountUsage[id] != limits {
            harnesses.accountUsage[id] = limits
        }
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
        // One independent task per account: keptOnly -> live runs end-to-end without waiting on
        // any slower sibling's keptOnly or live read.
        await withTaskGroup(of: Void.self) { group in
            for id in start {
                let service = services[id]
                let needsKept = !recheck
                group.addTask {
                    if needsKept,
                       let data = try? await harnesses.callAccounts(environment, .accountUsage, ["id": id, "keptOnly": true]) {
                        let parsed = usageReply(data)
                        if await applyKept(for: harnesses, id: id, limits: parsed.limits, isFresh: parsed.fresh, recheck: recheck, listed: listed) {
                            return
                        }
                    }
                    var params: [String: any Sendable] = ["id": id]
                    if let service, let text = await keychainText(service: service) {
                        params["claudeCredentials"] = text
                    }
                    let data = try? await harnesses.callAccounts(environment, .accountUsage, params)
                    let live = data.map(usageReply)
                    await applyLive(for: harnesses, id: id, limits: live?.limits, stale: live?.stale ?? false, listed: listed)
                }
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
