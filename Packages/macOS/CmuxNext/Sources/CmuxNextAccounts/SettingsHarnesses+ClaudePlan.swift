import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// A Claude Code login's plan, from `claude auth status --json` in its config folder (Leo,
/// 2026-11-05: "i meant can you do all of htem", the audit's "run `claude auth status` per config
/// folder when Settings or the picker opens (not from the daemon, so the keychain rule holds)").
///
/// acpmux lists Claude logins with no plan: on macOS the login is the keychain item, which the
/// daemon never reads on its own (cx-hh0vu). The app asks the CLI instead, only while the person has
/// Settings open, with `CLAUDE_CONFIG_DIR` set to an added account's folder. The CLI's answer names
/// `subscriptionType` (`pro`, `max`, `team`, `enterprise`) and `planTier` / `rateLimitTier`
/// (`max_5x`, `max_20x`, `ultra`) for a claude.ai login; only that word is kept, never a token,
/// and the email stays acpmux's.
nonisolated enum ClaudeAuthStatus {
    /// How long one `claude auth status` may take.
    static let timeout: Duration = .seconds(10)

    private static func nonEmpty(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func normalizedTier(_ value: JSONValue?) -> String? {
        guard let tier = nonEmpty(value)?.lowercased() else { return nil }
        switch tier {
        case "ultra", "max_20x", "default_claude_max_20x", "default_claude_ultra":
            return "ultra"
        case "max_5x", "default_claude_max_5x":
            return "max"
        default:
            return nil
        }
    }

    /// The plan of a `claude auth status --json` answer; nil when it is not a signed-in claude.ai login
    /// (an API key or a gateway names no subscription). Anthropic reports both Max (5x) and Ultra (20x)
    /// under `subscriptionType: "max"` and distinguishes them via `planTier` or `rateLimitTier`.
    static func plan(_ data: Data) -> String? {
        guard let root = try? JSONValue.parse(data), root["loggedIn"]?.boolValue == true,
              root["authMethod"]?.stringValue == "claude.ai" else { return nil }
        let oauth = root["claudeAiOauth"]
        if let tier = normalizedTier(root["planTier"])
            ?? normalizedTier(root["rateLimitTier"])
            ?? normalizedTier(oauth?["planTier"])
            ?? normalizedTier(oauth?["rateLimitTier"]) {
            return tier
        }
        return nonEmpty(root["subscriptionType"]) ?? nonEmpty(oauth?["subscriptionType"])
    }

    /// Runs `<claude> auth status --json`, in `home` when it is an added account's folder.
    @concurrent static func run(claude: String, home: String?) async -> Data? {
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_CONFIG_DIR"] = home
        let request = ProcessRequest(URL(fileURLWithPath: claude), ["auth", "status", "--json"],
                                     environment: environment, timeout: timeout)
        // A signed-out login exits 1 and still answers its JSON.
        return try? await AsyncProcess().run(request).output
    }
}

extension SettingsHarnesses {
    /// The program acpmux's health check found for the Claude Code harness, absolute.
    var claudeProgram: String? {
        let path = health["claude"]?["path"]?.stringValue
        return path.flatMap { $0.hasPrefix("/") ? $0 : nil }
    }

    /// How long cached `claude auth status` plan readings stay fresh before re-running the CLI.
    nonisolated static let claudePlanFreshWindow: Duration = .seconds(60)

    /// Asks each signed-in Claude login (not an API key) for its plan (``ClaudeAuthStatus``), all at once. Only the
    /// newest refresh writes; a login whose answer names no plan keeps none, and with no `claude`
    /// found or no signed-in Claude login no plan is kept (a signed-out login shows none).
    func readClaudePlans(generation mine: Int, recheck: Bool = false) async {
        // An API-key route is signed in but is no claude.ai login: it has no plan and no folder to ask in.
        let logins = (accounts ?? []).filter { $0.family == "claude" && $0.signedIn && !$0.key }.map { ($0.id, $0.home) }
        guard let claude = claudeProgram, !logins.isEmpty else {
            claudePlansReadAt = nil
            claudePlanLogins = []
            claudePlansInFlight = nil
            if !claudePlans.isEmpty { claudePlans = [:] }
            return
        }
        let loginKeys = logins.map { "\($0.0)=\($0.1 ?? "")" }
        if !recheck, let readAt = claudePlansReadAt,
           readAt.duration(to: .now) < Self.claudePlanFreshWindow,
           loginKeys == claudePlanLogins {
            return
        }
        let requestKey = ([claude] + loginKeys).joined(separator: "\0")
        let plans: [String: String]
        if !recheck, let inFlight = claudePlansInFlight, inFlight.key == requestKey {
            plans = await inFlight.task.value
        } else {
            let status = claudeStatus ?? { await ClaudeAuthStatus.run(claude: $0, home: $1) }
            let task = Task<[String: String], Never> {
                await withTaskGroup(of: (String, String?).self) { group in
                    for (id, home) in logins {
                        group.addTask { (id, await status(claude, home).flatMap(ClaudeAuthStatus.plan)) }
                    }
                    var found: [String: String] = [:]
                    for await (id, plan) in group { found[id] = plan }
                    return found
                }
            }
            let token = UUID()
            claudePlansInFlight = (id: token, key: requestKey, task: task)
            defer {
                if claudePlansInFlight?.id == token { claudePlansInFlight = nil }
            }
            plans = await task.value
        }
        guard mine == generation else { return }
        claudePlansReadAt = .now
        claudePlanLogins = loginKeys
        if claudePlans != plans { claudePlans = plans }
    }
}
