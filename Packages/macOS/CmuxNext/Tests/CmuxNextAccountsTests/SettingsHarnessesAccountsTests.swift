@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextPageContract
import Foundation
import Observation
import os
import Testing

/// Settings > Agents > Harnesses accounts (`_acpmux/accounts`): the page state, the gestures'
/// daemon calls, the shadow-home add and its sign-in line, with the daemon and terminal faked.
@MainActor struct SettingsHarnessesAccountsTests {
    @MainActor final class Terminal {
        var lines: [String] = []
    }

    struct Call: Sendable {
        let method: String
        let params: [String: String]
    }

    /// Holds each usage read until released, and says when the first one started.
    actor UsageGate {
        private var held = true
        private var started = false
        private var starting: [CheckedContinuation<Void, Never>] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            started = true
            starting.forEach { $0.resume() }
            starting = []
            guard held else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func untilStarted() async {
            guard !started else { return }
            await withCheckedContinuation { starting.append($0) }
        }

        func release() {
            held = false
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private nonisolated static let accountsReply = Data("""
    {"accounts":[
      {"id":"codex-login","family":"codex","name":"ChatGPT","home":null,"shadowOf":null,"signedIn":true,
       "plan":"pro","email":"alex@example.com","enabled":true,"builtin":true},
      {"id":"codex-2","family":"codex","name":"ChatGPT 2","home":"/Users/alex/.cmux/accounts/codex-2",
       "shadowOf":"/Users/alex/.codex","signedIn":false,"plan":null,"email":null,"enabled":false,"builtin":false}
    ]}
    """.utf8)

    private nonisolated static let usageReply = Data("""
    {"id":"codex-login","usageLimits":{"windows":[{"id":"session","usedPercent":22,"windowMins":300},
      {"id":"weekly","usedPercent":41,"windowMins":10080,"resetsAt":1790500000}],"plan":"pro"}}
    """.utf8)

    private func make(missing: Bool = false, usageGate: UsageGate? = nil, refresh: Bool = true, reply: Data = accountsReply) async -> (harnesses: SettingsHarnesses, terminal: Terminal,
                                                       calls: OSAllocatedUnfairLock<[Call]>) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-accounts-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let terminal = Terminal()
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "codex", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex","checkedAt":1700000000000}]}"#.utf8) },
            openTerminal: { terminal.lines.append($0); return true },
            accountsCall: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    if let list = value as? [String] { return list.joined(separator: ",") }
                    return nil
                }
                calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                if missing { throw AcpmuxRPCError(code: -32601, message: "method not found") }
                switch method {
                case .accounts: return reply
                case .accountUsage:
                    await usageGate?.pass()
                    return Self.usageReply
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))
        if refresh { await harnesses.refresh() }
        return (harnesses, terminal, calls)
    }

    /// The usage asks a refresh made, in a fixed order (the reads run side by side).
    private static func usageAsks(_ calls: OSAllocatedUnfairLock<[Call]>) -> [[String: String]] {
        calls.withLock { $0 }.filter { $0.method == "_acpmux/account/usage" }.map(\.params)
            .sorted { ($0["id"] ?? "") + ($0["keptOnly"] ?? "") < ($1["id"] ?? "") + ($1["keptOnly"] ?? "") }
    }

    /// One kept-numbers ask and one fresh read for the signed-in Codex login and Antigravity's login.
    private static let keptThenFresh: [[String: String]] = [
        ["id": "antigravity-login"], ["id": "antigravity-login", "keptOnly": "true"],
        ["id": "codex-login"], ["id": "codex-login", "keptOnly": "true"],
    ]

    private func gesture() -> PageCallContext {
        PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: true, gestureEvent: 1)
    }

    @Test func statePassesAccountsWithFoldersUnderHomeAndTheCheckTime() async throws {
        let h = await make()
        let accounts = try #require(h.harnesses.state["accounts"]?.arrayValue)
        #expect(accounts.map { $0["id"]?.stringValue } == ["codex-login", "codex-2"])
        #expect(accounts[0]["home"] == .null)
        #expect(accounts[0]["defaultHome"] == .string("~/.codex"))
        #expect(accounts[0]["plan"] == .string("pro"))
        #expect(accounts[0]["email"] == .string("alex@example.com"))
        #expect(accounts[1]["home"] == .string("~/.cmux/accounts/codex-2"))
        #expect(accounts[1]["shadowOf"] == .string("~/.codex"))
        let row = try #require(h.harnesses.state["harnesses"]?.arrayValue?.first)
        #expect(row["checkedAt"] == .number(1_700_000_000_000))
    }

    /// Usage at rest (`_acpmux/account/usage`): asked twice per signed-in account and Antigravity's
    /// login when the page refreshes (the kept numbers, then a fresh read), and passed under that
    /// account; a signed-out one is not asked and shows none.
    @Test func refreshReadsEachSignedInCodexAccountsUsageAndPassesItInItsRow() async throws {
        let h = await make()
        #expect(Self.usageAsks(h.calls) == Self.keptThenFresh)
        let accounts = try #require(h.harnesses.state["accounts"]?.arrayValue)
        let usage = try #require(accounts[0]["usage"])
        #expect(usage["plan"] == .string("pro"))
        #expect(usage["windows"]?.arrayValue?.map { $0["id"]?.stringValue } == ["session", "weekly"])
        #expect(usage["windows"]?.arrayValue?.last?["resetsAt"] == .number(1_790_500_000))
        #expect(accounts[1]["usage"] == .null)
        #expect(SettingsHarnesses.usageLimits(Data(#"{"id":"x","usageLimits":null,"skipped":"keychain"}"#.utf8)) == .null)
    }

    /// An API-key Codex account has no plan limits (acpmux refuses the read): it is never asked. A
    /// signed-in Claude login is (acpmux answers from its chats' saved limits); a signed-out one is not.
    @Test func anApiKeyCodexAccountsUsageIsNotRead() throws {
        let rows: [JSONValue] = [
            ["id": "codex-login", "family": "codex", "signedIn": true],
            ["id": "codex-key", "family": "codex", "signedIn": true, "key": true],
            ["id": "claude-login", "family": "claude", "signedIn": true],
            ["id": "claude-2", "family": "claude", "signedIn": false],
            ["id": "antigravity-3", "family": "antigravity", "signedIn": true],
            ["id": "antigravity-key", "family": "antigravity", "signedIn": true, "key": true],
            ["id": "antigravity-4", "family": "antigravity", "signedIn": false],
        ]
        #expect(SettingsHarnesses.usageAccounts(rows.compactMap(SettingsProviderAccount.init)) == ["codex-login", "claude-login", "antigravity-3"])
    }

    /// Newer daemons list `antigravity-login` directly in `_acpmux/accounts`: read it once when
    /// signed in (never duplicated via `nativeUsageIds`), skip it when signed out, and also read
    /// signed-in isolated Antigravity accounts.
    @Test func refreshReadsIsolatedAntigravityAccountsAndDeduplicatesNativeLogin() async throws {
        let withSignedIn = try JSONSerialization.data(withJSONObject: ["accounts": [
            ["id": "antigravity-login", "family": "antigravity", "name": "Antigravity", "signedIn": true, "enabled": true, "builtin": true],
            ["id": "antigravity-3", "family": "antigravity", "name": "Antigravity 3", "signedIn": true, "enabled": true],
            ["id": "antigravity-4", "family": "antigravity", "name": "Antigravity 4", "signedIn": false, "enabled": true],
        ]])
        let h1 = await make(reply: withSignedIn)
        #expect(Self.usageAsks(h1.calls) == [
            ["id": "antigravity-3"], ["id": "antigravity-3", "keptOnly": "true"],
            ["id": "antigravity-login"], ["id": "antigravity-login", "keptOnly": "true"],
        ])
        let withSignedOut = try JSONSerialization.data(withJSONObject: ["accounts": [
            ["id": "antigravity-login", "family": "antigravity", "name": "Antigravity", "signedIn": false, "enabled": true, "builtin": true],
            ["id": "antigravity-3", "family": "antigravity", "name": "Antigravity 3", "signedIn": true, "enabled": true],
        ]])
        let h2 = await make(reply: withSignedOut)
        #expect(Self.usageAsks(h2.calls) == [
            ["id": "antigravity-3"], ["id": "antigravity-3", "keptOnly": "true"],
        ])
    }

    /// A refresh while an account's usage read runs starts no second one (the daemon caches only
    /// a finished read), and the running read still shows its answer when it ends.
    @Test func aRefreshDuringAUsageReadStartsNoSecondReadForThatAccount() async throws {
        let gate = UsageGate()
        let h = await make(usageGate: gate, refresh: false)
        let first = Task { await h.harnesses.refresh() }
        await gate.untilStarted()
        await h.harnesses.refresh()
        await gate.release()
        await first.value
        #expect(Self.usageAsks(h.calls) == Self.keptThenFresh)
        let accounts = try #require(h.harnesses.state["accounts"]?.arrayValue)
        #expect(accounts[0]["usage"]?["plan"] == .string("pro"))
        #expect(h.harnesses.usageReading.isEmpty)
    }

    @Test func aDaemonWithoutAccountsLeavesThemOut() async {
        let h = await make(missing: true)
        #expect(h.harnesses.state["accounts"] == .null)
    }

    @Test func addMakesACodexShadowHomeThenTypesItsSignIn() async throws {
        let h = await make()
        _ = try await h.harnesses.run(["action": "accountAdd", "family": "codex"], context: gesture())
        let add = try #require(h.calls.withLock { $0 }.first { $0.method == "_acpmux/route/add" })
        #expect(add.params == ["id": "codex-3", "name": "ChatGPT 3", "kind": "direct-subscription", "families": "codex",
                               "accountHome": "/Users/alex/.cmux/accounts/codex-3", "shadow": "true"])
        let line = try #require(h.terminal.lines.last)
        #expect(line.hasPrefix("CODEX_HOME='/Users/alex/.cmux/accounts/codex-3' "))
        #expect(line.hasSuffix("'harness' 'login' '--' 'codex'"))
    }

    @Test func signInUsesTheListedFolderAndTheSwitchSetsEnabled() async throws {
        let h = await make()
        _ = try await h.harnesses.run(["action": "accountSignIn", "account": "codex-2"], context: gesture())
        #expect(h.terminal.lines.last?.hasPrefix("CODEX_HOME='/Users/alex/.cmux/accounts/codex-2' ") == true)
        // The CLI's own login signs in with no folder of its own.
        _ = try await h.harnesses.run(["action": "accountSignIn", "account": "codex-login"], context: gesture())
        #expect(h.terminal.lines.last?.contains("CODEX_HOME") == false)
        _ = try await h.harnesses.run(["action": "accountEnable", "account": "codex-2", "on": true], context: gesture())
        let set = try #require(h.calls.withLock { $0 }.last { $0.method == "_acpmux/account/set" })
        #expect(set.params == ["id": "codex-2", "enabled": "true"])
    }

    @Test(arguments: ["accountEnable", "accountAdd", "accountSignIn"])
    func accountGesturesNeedThePerson(action: String) async {
        let h = await make()
        let script = PageCallContext(page: "cmux.settings", origin: "page", confirmed: false, opid: "op", userGesture: false, gestureEvent: nil)
        await #expect(throws: PageError.self) {
            _ = try await h.harnesses.run(["action": .string(action), "account": "codex-2", "family": "codex", "on": true],
                                          context: script)
        }
        #expect(h.terminal.lines.isEmpty)
        // Only the refresh's reads: the list and the usage of each signed-in Codex account.
        #expect(h.calls.withLock { $0 }.allSatisfy { ["_acpmux/accounts", "_acpmux/account/usage"].contains($0.method) })
    }

    /// Daemon-authoritative freshness: while `keptOnly` reports `fresh: true`, both the first open
    /// and subsequent revisits skip live/Keychain reads; once the daemon reports `fresh: false`,
    /// revisit proceeds to the live read; explicit `recheck: true` always bypasses `keptOnly`
    /// without starting a client-side freshness window.
    @Test func freshKeptUsageSkipsRedundantLiveRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-fresh-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let daemonFresh = OSAllocatedUnfairLock<Bool>(initialState: true)
        let freshReply = Data(#"{"id":"codex-login","kept":true,"fresh":true,"usageLimits":{"windows":[{"id":"session","usedPercent":12,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let expiredKept = Data(#"{"id":"codex-login","kept":true,"fresh":false,"usageLimits":{"windows":[{"id":"session","usedPercent":12,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let liveReply = Data(#"{"id":"codex-login","usageLimits":{"windows":[{"id":"session","usedPercent":25,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "codex", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    return nil
                }
                calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                switch method {
                case .accounts: return Self.accountsReply
                case .accountUsage:
                    if (params["keptOnly"] as? Bool) == true {
                        return daemonFresh.withLock { $0 } ? freshReply : expiredKept
                    }
                    return liveReply
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))
        await harnesses.refresh()
        #expect(Self.usageAsks(calls) == [
            ["id": "antigravity-login", "keptOnly": "true"],
            ["id": "codex-login", "keptOnly": "true"],
        ])
        #expect(harnesses.state["usagePending"] == .array([]))
        let accounts = try #require(harnesses.state["accounts"]?.arrayValue)
        #expect(accounts[0]["usage"]?["plan"] == .string("pro"))

        // Revisit while daemon's TTL is still fresh: checks keptOnly, skips live/Keychain.
        calls.withLock { $0.removeAll() }
        await harnesses.refresh(recheck: false)
        #expect(Self.usageAsks(calls) == [
            ["id": "antigravity-login", "keptOnly": "true"],
            ["id": "codex-login", "keptOnly": "true"],
        ])

        // Explicit recheck bypasses keptOnly and runs live reads, without creating a client TTL.
        calls.withLock { $0.removeAll() }
        await harnesses.refresh(recheck: true)
        #expect(Self.usageAsks(calls) == [
            ["id": "antigravity-login"],
            ["id": "codex-login"],
        ])
        #expect(harnesses.accountUsage["codex-login"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(25))

        // Once daemon's TTL expires (`fresh: false`), revisit proceeds to live read even right after recheck.
        daemonFresh.withLock { $0 = false }
        calls.withLock { $0.removeAll() }
        await harnesses.refresh(recheck: false)
        #expect(Self.usageAsks(calls) == Self.keptThenFresh)
    }

    /// A fresh empty `keptOnly` reply (`usageLimits: null`, `fresh: true`) skips the Keychain and
    /// live read and clears `usagePending` without leaving stale limits behind.
    @Test func freshEmptyKeptReplySkipsLiveRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-empty-fresh-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let emptyFresh = Data(#"{"id":"codex-login","kept":true,"fresh":true,"stale":false,"usageLimits":null}"#.utf8)
        let parsed = SettingsAccountUsage.usageReply(emptyFresh)
        #expect(parsed.limits == .null)
        #expect(parsed.fresh == true)
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "codex", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    return nil
                }
                calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                switch method {
                case .accounts: return Self.accountsReply
                case .accountUsage: return emptyFresh
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))
        await harnesses.refresh()
        #expect(Self.usageAsks(calls) == [
            ["id": "antigravity-login", "keptOnly": "true"],
            ["id": "codex-login", "keptOnly": "true"],
        ])
        #expect(harnesses.accountUsage["codex-login"] == nil)
        #expect(harnesses.usagePending.isEmpty)
        #expect(harnesses.usageReading.isEmpty)
    }

    /// An explicit `recheck: true` on an unopened account hydrates saved meters immediately via
    /// `keptOnly` while the live read is in flight, and still runs the live read even if kept is fresh.
    @Test func recheckHydratesUnshownAccountBeforeLiveRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-recheck-kept-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let liveGate = UsageGate()
        let keptFresh = Data(#"{"id":"codex-login","kept":true,"fresh":true,"usageLimits":{"windows":[{"id":"session","usedPercent":14,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let liveReply = Data(#"{"id":"codex-login","usageLimits":{"windows":[{"id":"session","usedPercent":44,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "codex", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, params in
                switch method {
                case .accounts: return Self.accountsReply
                case .accountUsage:
                    if (params["keptOnly"] as? Bool) == true { return keptFresh }
                    await liveGate.pass()
                    return liveReply
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))

        let task = Task { await harnesses.refresh(recheck: true) }
        await liveGate.untilStarted()
        // Saved meters are already visible before the live read finishes.
        #expect(harnesses.accountUsage["codex-login"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(14))
        #expect(!harnesses.usagePending.contains("codex-login"))
        await liveGate.release()
        await task.value
        // Live read still ran despite kept reporting fresh: true.
        #expect(harnesses.accountUsage["codex-login"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(44))
    }

    /// A `stale: true` fallback displays its limits without blocking future revalidation when the
    /// daemon reports `fresh: false` on the next visit.
    @Test func staleLiveFallbackRevalidatesOnNextVisit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-stale-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let staleLive = Data(#"{"id":"codex-login","stale":true,"fresh":true,"error":"offline","usageLimits":{"windows":[{"id":"session","usedPercent":33,"windowMins":300}],"plan":"pro"}}"#.utf8)
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "codex", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, params in
                let flat = params.compactMapValues { value -> String? in
                    if let text = value as? String { return text }
                    if let flag = value as? Bool { return flag ? "true" : "false" }
                    return nil
                }
                calls.withLock { $0.append(Call(method: method.rawValue, params: flat)) }
                switch method {
                case .accounts: return Self.accountsReply
                case .accountUsage:
                    if (params["keptOnly"] as? Bool) == true {
                        return Data(#"{"id":"codex-login","kept":true,"fresh":false,"usageLimits":null}"#.utf8)
                    }
                    return staleLive
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))
        await harnesses.refresh()
        #expect(harnesses.accountUsage["codex-login"]?["plan"] == .string("pro"))
        #expect(SettingsAccountUsage.usageReply(staleLive).fresh == false)
        calls.withLock { $0.removeAll() }
        await harnesses.refresh(recheck: false)
        #expect(Self.usageAsks(calls) == Self.keptThenFresh)
    }

    /// While an initial unshown read is in flight, `usagePending` names that account so Settings
    /// reserves fixed-geometry slots; once it lands, `usagePending` clears.
    @Test func usagePendingTracksUnshownReadsUntilSettled() async throws {
        let gate = UsageGate()
        let h = await make(usageGate: gate, refresh: false)
        let first = Task { await h.harnesses.refresh() }
        await gate.untilStarted()
        let pending = h.harnesses.state["usagePending"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(pending.contains("codex-login"))
        await gate.release()
        await first.value
        #expect(h.harnesses.state["usagePending"] == .array([]))
    }

    /// A fast account completes BOTH its kept snapshot and its live refresh immediately while a
    /// slow sibling account is still blocked inside `keptOnly`.
    @Test func fastAccountPublishesImmediatelyWithoutWaitingForSlowAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-stream-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let slowKeptGate = UsageGate()
        let slowLiveGate = UsageGate()
        let twoAccounts = try JSONSerialization.data(withJSONObject: ["accounts": [
            ["id": "antigravity-login", "family": "antigravity", "name": "Antigravity", "signedIn": true, "enabled": true, "builtin": true],
            ["id": "antigravity-3", "family": "antigravity", "name": "Antigravity 3", "signedIn": true, "enabled": true],
        ]])
        let fastKept = Data(#"{"id":"antigravity-login","kept":true,"fresh":false,"usageLimits":{"windows":[{"id":"session","usedPercent":10,"windowMins":300}]}}"#.utf8)
        let fastLive = Data(#"{"id":"antigravity-login","usageLimits":{"windows":[{"id":"session","usedPercent":55,"windowMins":300}]}}"#.utf8)
        let slowLive = Data(#"{"id":"antigravity-3","usageLimits":{"windows":[{"id":"session","usedPercent":80,"windowMins":300}]}}"#.utf8)

        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "antigravity", kind: "acp", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"antigravity"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, params in
                switch method {
                case .accounts: return twoAccounts
                case .accountUsage:
                    let id = params["id"] as? String ?? ""
                    let keptOnly = (params["keptOnly"] as? Bool) == true
                    if id == "antigravity-login" {
                        return keptOnly ? fastKept : fastLive
                    }
                    if keptOnly {
                        await slowKeptGate.pass()
                        return Data(#"{"id":"antigravity-3","kept":true,"fresh":false,"usageLimits":null}"#.utf8)
                    }
                    await slowLiveGate.pass()
                    return slowLive
                default: return Data("{}".utf8)
                }
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))

        let task = Task { await harnesses.refresh() }
        // While slow account is STILL blocked inside keptOnly, fast account finishes BOTH its
        // keptOnly snapshot AND its live refresh without waiting on the slow sibling.
        await slowKeptGate.untilStarted()
        while harnesses.accountUsage["antigravity-login"]?["windows"]?.arrayValue?.first?["usedPercent"] != .number(55) {
            await withCheckedContinuation { cont in
                withObservationTracking {
                    _ = harnesses.accountUsage["antigravity-login"]
                } onChange: {
                    cont.resume()
                }
            }
        }
        #expect(harnesses.accountUsage["antigravity-login"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(55))
        #expect(!harnesses.usagePending.contains("antigravity-login"))
        #expect(harnesses.usagePending.contains("antigravity-3"))

        await slowKeptGate.release()
        await slowLiveGate.untilStarted()
        await slowLiveGate.release()
        await task.value
        #expect(harnesses.accountUsage["antigravity-3"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(80))
        #expect(harnesses.usagePending.isEmpty)
    }
}
