import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// One account/usage request. Claude's id is reusable, so a different login at the same id
/// must be able to start its own read and invalidate the old one.
nonisolated struct AccountUsageRead: Equatable, Sendable {
    let id: String
    let isClaude: Bool
    private let home: String?
    private let email: String?
    private let service: String?

    init?(_ account: SettingsProviderAccount) {
        guard account.signedIn, !account.key, ["codex", "claude"].contains(account.family) else { return nil }
        id = account.id
        isClaude = account.family == "claude"
        home = isClaude ? account.home : nil
        email = isClaude ? account.email : nil
        service = isClaude ? account.keychainService : nil
    }

    /// Antigravity's own login is read even when it has no listed account.
    init(native id: String) {
        self.id = id
        isClaude = false
        home = nil
        email = nil
        service = nil
    }

    /// Only the signed app requests this Keychain item while Settings is open, for one read.
    /// The daemon can also use the login's credentials file. Never store the credential here.
    @concurrent func parameters() async -> [String: any Sendable] {
        var params: [String: any Sendable] = ["id": id]
        guard let service else { return params }
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/security"),
                                     ["find-generic-password", "-s", service, "-w"], timeout: .seconds(5))
        guard let result = try? await AsyncProcess().run(request), result.succeeded else { return params }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { params["claudeCredentials"] = text }
        return params
    }

    /// Claude's daemon reply can also be a disk snapshot, a saved chat (no observation time),
    /// or the last in-memory answer of any age if credentials were unavailable. Only a successful
    /// read for this login within the daemon's one-minute freshness interval can drive its meters.
    func limits(_ data: Data) -> JSONValue {
        guard let reply = try? JSONValue.parse(data), let limits = reply["usageLimits"],
              limits["windows"]?.arrayValue != nil else { return .null }
        if isClaude {
            guard reply["id"]?.stringValue == id, reply["stale"]?.boolValue != true,
                  reply["kept"]?.boolValue != true, let updated = reply["updatedAt"]?.doubleValue,
                  (0.0...60.0).contains(Date().timeIntervalSince1970 - updated / 1000) else { return .null }
        }
        return limits
    }
}

extension SettingsHarnesses {
    nonisolated static let nativeUsageIds = ["antigravity-login"]

    func replaceAccounts(with next: [SettingsProviderAccount]?) {
        let incoming = Dictionary((next ?? []).compactMap(AccountUsageRead.init).map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        for old in (accounts ?? []).compactMap(AccountUsageRead.init) where old.isClaude || incoming[old.id]?.isClaude == true {
            if incoming[old.id] == old { continue }
            if accountUsage[old.id] != nil { accountUsage[old.id] = nil }
            usageReading[old.id] = nil
        }
        accounts = next
    }

    /// Read each login once. A Claude disk snapshot is keyed only by id, so never paint it
    /// while waiting for the login's own response. Other providers keep the fast first paint.
    func readAccountUsage(_ environment: AcpmuxEnvironment, generation mine: Int) async {
        let reads = (accounts ?? []).compactMap(AccountUsageRead.init) + Self.nativeUsageIds.map(AccountUsageRead.init(native:))
        let start = reads.filter { usageReading[$0.id] == nil }
        for read in start {
            usageReading[read.id] = mine
            if read.isClaude, accountUsage[read.id] != nil { accountUsage[read.id] = nil }
        }
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for read in start where !read.isClaude && accountUsage[read.id] == nil {
                group.addTask { [self] in
                    let data = try? await callAccounts(environment, .accountUsage, ["id": read.id, "keptOnly": true])
                    return (read.id, data.map(read.limits))
                }
            }
            for await (id, limits) in group {
                if usageReading[id] == mine, let limits, limits != .null, accountUsage[id] == nil { accountUsage[id] = limits }
            }
        }
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for read in start where usageReading[read.id] == mine {
                group.addTask { [self] in
                    let params = await read.parameters()
                    let data = try? await callAccounts(environment, .accountUsage, params)
                    return (read.id, data.map(read.limits))
                }
            }
            // A disconnect or login change can invalidate an outstanding read.
            for await (id, limits) in group {
                guard usageReading[id] == mine else { continue }
                usageReading[id] = nil
                if let limits, limits != .null { accountUsage[id] = limits }
            }
        }
        if mine == generation {
            let listed = Set(reads.map(\.id))
            let remaining = accountUsage.filter { listed.contains($0.key) }
            if remaining.count != accountUsage.count { accountUsage = remaining }
        }
    }
}
