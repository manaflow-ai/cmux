@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation
import os
import Testing
@testable import CmuxNextApp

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
    {"id":"codex-login","updatedAt":1797000000000,"usageLimits":{"windows":[{"id":"session","usedPercent":22,"windowMins":300},
      {"id":"weekly","usedPercent":41,"windowMins":10080,"resetsAt":4102444800}],"plan":"pro"}}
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

    /// What a row shows for a daemon reply: its `usageLimits`, with the reply's `updatedAt` as `readAt`.
    private static func shown(_ reply: Data) throws -> JSONValue {
        let value = try JSONValue.parse(reply)
        var fields = try #require(value["usageLimits"]?.objectValue)
        if let at = value["updatedAt"] { fields["readAt"] = at }
        return .object(fields)
    }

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
        #expect(usage["windows"]?.arrayValue?.last?["resetsAt"] == .number(4_102_444_800))
        #expect(usage["readAt"] == .number(1_797_000_000_000))
        #expect(accounts[1]["usage"] == .null)
        #expect(AccountUsageRead(native: "x").limits(Data(#"{"id":"x","usageLimits":null,"skipped":"keychain"}"#.utf8)) == .null)
    }

    /// The same replies Settings receives from account/usage. No service names or real credentials.
    @Test func claudeRowsShowOnlyTheirOwnCurrentUsage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let rows = Data("""
        {"accounts":[
          {"id":"studio","family":"claude","home":"/fixture/studio","signedIn":true},
          {"id":"claude-login","family":"claude","builtin":true,"signedIn":true}
        ]}
        """.utf8)
        let now = Int(Date().timeIntervalSince1970)
        func reply(_ id: String, _ session: Int, _ weekly: Int, _ reset: Int, _ metadata: String) -> Data {
            Data("""
            {"id":"\(id)",\(metadata),"usageLimits":{"windows":[
              {"id":"session","usedPercent":\(session),"windowMins":300,"resetsAt":\(reset)},
              {"id":"weekly","usedPercent":\(weekly),"windowMins":10080,"resetsAt":\(now + 300000)}
            ]}}
            """.utf8)
        }
        let current = #""updatedAt":\#(now * 1000)"#
        let personal = reply("claude-login", 16, 45, now + 6000, current)
        let studio = reply("studio", 34, 12, now + 14400, current)
        let kept = reply("studio", 87, 32, now + 2100, #""kept":true,"updatedAt":1"#)
        let answer = OSAllocatedUnfairLock(initialState: studio)
        let harnesses = SettingsHarnesses(environment: { environment }, fetch: { _ in [] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[]}"#.utf8) }, openTerminal: { _ in false },
            accountsCall: { _, method, params in
                if method == .accounts { return rows }
                guard method == .accountUsage else { return Data("{}".utf8) }
                switch params["id"] as? String {
                case "claude-login": return personal
                case "studio": return params["keptOnly"] as? Bool == true ? kept : answer.withLock { $0 }
                default: return Data("{}".utf8)
                }
            })
        func usage(_ id: String) -> JSONValue? {
            harnesses.state["accounts"]?.arrayValue?.first { $0["id"] == .string(id) }?["usage"]
        }
        let studioLimits = try Self.shown(studio)
        let personalLimits = try Self.shown(personal)
        await harnesses.refresh()
        #expect(usage("studio") == studioLimits)
        #expect(usage("claude-login") == personalLimits)

        // Failed reads can return old windows from memory, disk, or a chat with no observation time.
        // A reply for another login and a successful empty read must also clear the old meters.
        for unavailable in [
            reply("studio", 87, 32, now + 2100, #""stale":true,"updatedAt":\#(now * 1000)"#),
            kept, reply("studio", 87, 32, now + 2100, #""updatedAt":1"#),
            reply("studio", 87, 32, now + 2100, #""plan":"pro""#),
            personal, Data(#"{"id":"studio","usageLimits":null}"#.utf8),
        ] {
            answer.withLock { $0 = unavailable }
            await harnesses.refresh()
            #expect(usage("studio") == .null)
            #expect(usage("claude-login") == personalLimits)
        }
        let resumed = reply("studio", 68, 14, now + 14400, current)
        answer.withLock { $0 = resumed }
        await harnesses.refresh()
        let resumedLimits = try Self.shown(resumed)
        #expect(usage("studio") == resumedLimits)
    }

    /// A follow-up report: Settings showed a 5-hour window at 50% whose reset had passed three days
    /// before, taken from whichever chat answered last. Two Claude logins each show only their own
    /// current read; a chat's saved windows (no reading time) never show, a window whose reset has
    /// passed is dropped rather than shown as use, and each row carries the time it was read.
    /// Synthetic numbers and folders only.
    @Test func claudeRowsDropPassedWindowsAndSayWhenEachLoginWasRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let rows = Data("""
        {"accounts":[
          {"id":"claude-login","family":"claude","builtin":true,"signedIn":true},
          {"id":"claude-2","family":"claude","home":"/fixture/home","signedIn":true}
        ]}
        """.utf8)
        let now = Int(Date().timeIntervalSince1970)
        let readAt = now * 1000 - 2000
        func reply(_ id: String, _ metadata: String, _ session: Int, _ sessionReset: Int, _ weekly: Int) -> Data {
            Data("""
            {"id":"\(id)",\(metadata),"usageLimits":{"windows":[
              {"id":"session","usedPercent":\(session),"windowMins":300,"resetsAt":\(sessionReset)},
              {"id":"weekly","usedPercent":\(weekly),"windowMins":10080,"resetsAt":\(now + 400_000)}
            ]}}
            """.utf8)
        }
        // What the chats saved for the second login: no reading time, a reset three days gone.
        let chatTail = reply("claude-2", #""stale":true,"error":"read failed""#, 50, now - 3 * 86_400, 17)
        let personal = reply("claude-login", #""updatedAt":\#(readAt)"#, 35, now + 3 * 3600, 42)
        // The daemon answers a read again for a minute, so a 5-hour reset can pass inside it.
        let home = reply("claude-2", #""updatedAt":\#(readAt)"#, 6, now - 1, 17)
        let answer = OSAllocatedUnfairLock(initialState: chatTail)
        let harnesses = SettingsHarnesses(environment: { environment }, fetch: { _ in [] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[]}"#.utf8) }, openTerminal: { _ in false },
            accountsCall: { _, method, params in
                if method == .accounts { return rows }
                guard method == .accountUsage else { return Data("{}".utf8) }
                switch params["id"] as? String {
                case "claude-login": return personal
                case "claude-2": return answer.withLock { $0 }
                default: return Data("{}".utf8)
                }
            })
        func usage(_ id: String) -> JSONValue? {
            harnesses.state["accounts"]?.arrayValue?.first { $0["id"] == .string(id) }?["usage"]
        }
        func used(_ id: String) -> [Double?]? { usage(id)?["windows"]?.arrayValue?.map { $0["usedPercent"]?.doubleValue } }

        await harnesses.refresh()
        #expect(usage("claude-2") == .null)
        #expect(used("claude-login") == [35, 42])
        #expect(usage("claude-login")?["readAt"] == .number(Double(readAt)))

        answer.withLock { $0 = home }
        await harnesses.refresh()
        #expect(usage("claude-2")?["windows"]?.arrayValue?.map { $0["id"]?.stringValue } == ["weekly"])
        #expect(used("claude-2") == [17])
        #expect(usage("claude-2")?["readAt"] == .number(Double(readAt)))
        #expect(used("claude-login") == [35, 42])
    }

    /// Another provider's kept answer may be hours old: it keeps its reading time, so the row can say
    /// so, and loses its passed windows; with none left it shows nothing.
    @Test func aKeptAnswerKeepsItsReadingTimeAndLosesPassedWindows() throws {
        let read = AccountUsageRead(native: "antigravity-login")
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let kept = Data("""
        {"id":"antigravity-login","kept":true,"updatedAt":1796990000000,"usageLimits":{"windows":[
          {"id":"session","usedPercent":64,"resetsAt":1796999000},
          {"id":"weekly","usedPercent":30,"resetsAt":1797300000}]}}
        """.utf8)
        let shown = read.limits(kept, now: now)
        #expect(shown["windows"]?.arrayValue?.map { $0["id"]?.stringValue } == ["weekly"])
        #expect(shown["readAt"] == .number(1_796_990_000_000))
        let passed = Data("""
        {"id":"antigravity-login","kept":true,"updatedAt":1796990000000,"usageLimits":{"windows":[
          {"id":"session","usedPercent":64,"resetsAt":1796999000}]}}
        """.utf8)
        #expect(read.limits(passed, now: now) == .null)
        let noTime = Data(#"{"id":"antigravity-login","usageLimits":{"windows":[{"id":"weekly","usedPercent":3}]}}"#.utf8)
        #expect(read.limits(noTime, now: now)["readAt"] == nil)
    }

    @Test func replacingAClaudeLoginDropsItsOutstandingUsageRead() async throws {
        let gate = UsageGate()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let replaced = OSAllocatedUnfairLock(initialState: false)
        let harnesses = SettingsHarnesses(environment: { environment }, fetch: { _ in [] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[]}"#.utf8) }, openTerminal: { _ in false },
            accountsCall: { _, method, params in
                let second = replaced.withLock { $0 }
                if method == .accounts {
                    let folder = second ? "new" : "old"
                    return Data("""
                    {"accounts":[{"id":"studio","family":"claude","home":"/fixture/\(folder)","signedIn":true}]}
                    """.utf8)
                }
                guard method == .accountUsage, params["id"] as? String == "studio" else { return Data("{}".utf8) }
                if !second { await gate.pass() }
                let now = Int(Date().timeIntervalSince1970 * 1000)
                return Data("""
                {"id":"studio","updatedAt":\(now),"usageLimits":{"windows":[
                  {"id":"session","usedPercent":\(second ? 24 : 89),"windowMins":300}
                ]}}
                """.utf8)
            })
        let first = Task { await harnesses.refresh() }
        await gate.untilStarted()
        replaced.withLock { $0 = true }
        await harnesses.refresh()
        await gate.release()
        await first.value
        let row = try #require(harnesses.state["accounts"]?.arrayValue?.first)
        #expect(row["home"] == .string("/fixture/new"))
        #expect(row["usage"]?["windows"]?.arrayValue?.first?["usedPercent"] == .number(24))
        #expect(harnesses.usageReading.isEmpty)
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
}
