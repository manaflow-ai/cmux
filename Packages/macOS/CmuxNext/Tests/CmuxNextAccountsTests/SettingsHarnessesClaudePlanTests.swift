@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
import CmuxNextPageContract
import Foundation
import os
import Testing

/// Settings > Agents > Harnesses: each signed-in Claude login's plan comes from `claude auth status`
/// in its own folder, run by the app with the `claude` acpmux's health check found.
@MainActor struct SettingsHarnessesClaudePlanTests {
    struct Asked: Sendable, Equatable {
        let program: String
        let home: String?
    }

    private nonisolated static let accountsReply = Data("""
    {"accounts":[
      {"id":"claude-2","family":"claude","name":"Claude 2","home":"/Users/alex/.cmux/accounts/claude-2",
       "shadowOf":null,"signedIn":true,"plan":null,"email":null,"enabled":true,"builtin":false},
      {"id":"claude-3","family":"claude","name":"Claude 3","home":"/Users/alex/.cmux/accounts/claude-3",
       "shadowOf":null,"signedIn":false,"plan":null,"email":null,"enabled":true,"builtin":false},
      {"id":"claude-key","family":"claude","name":"Work key","home":null,"shadowOf":null,"signedIn":true,
       "plan":null,"email":null,"enabled":true,"builtin":false,"key":true},
      {"id":"claude-login","family":"claude","name":"Claude Code login","home":null,"shadowOf":null,
       "signedIn":true,"plan":null,"email":"alex@example.com","enabled":true,"builtin":true}
    ]}
    """.utf8)

    private func make(path: String? = "/opt/homebrew/bin/claude")
        async -> (harnesses: SettingsHarnesses, asked: OSAllocatedUnfairLock<[Asked]>) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-claude-plan-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let asked = OSAllocatedUnfairLock<[Asked]>(initialState: [])
        let health = path.map { #"{"harnesses":[{"id":"claude","path":"\#($0)"}]}"# } ?? #"{"harnesses":[{"id":"claude"}]}"#
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "claude", kind: "claude-stdio", source: "path")] },
            fetchHealth: { _, _ in Data(health.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, _ in method == .accounts ? Self.accountsReply : Data("{}".utf8) },
            claudeStatus: { program, home in
                asked.withLock { $0.append(Asked(program: program, home: home)) }
                let plan = home == nil ? "max" : "pro"
                return Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"\#(plan)"}"#.utf8)
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))
        await harnesses.refresh()
        return (harnesses, asked)
    }

    @Test func eachSignedInClaudeLoginGetsItsPlanFromItsOwnFolder() async throws {
        let h = await make()
        let accounts = try #require(h.harnesses.state["accounts"]?.arrayValue)
        let plans = Dictionary(uniqueKeysWithValues: accounts.map { ($0["id"]?.stringValue ?? "", $0["plan"]) })
        #expect(plans["claude-2"] == .string("pro"))
        #expect(plans["claude-login"] == .string("max"))
        #expect(plans["claude-3"] == .null, "a signed-out login is not asked")
        #expect(plans["claude-key"] == .null, "an API-key route is not a claude.ai login")
        let asked = h.asked.withLock { $0 }.sorted { ($0.home ?? "") < ($1.home ?? "") }
        #expect(asked == [Asked(program: "/opt/homebrew/bin/claude", home: nil),
                          Asked(program: "/opt/homebrew/bin/claude", home: "/Users/alex/.cmux/accounts/claude-2")])
    }

    @Test func aPlanShownBeforeGoesWhenNothingCanBeAsked() async throws {
        let h = await make()
        h.harnesses.accounts = h.harnesses.accounts?.filter { $0.family != "claude" }
        await h.harnesses.readClaudePlans(generation: h.harnesses.generation)
        #expect(h.harnesses.claudePlans.isEmpty)
    }

    @Test func noClaudeFoundAsksNothing() async throws {
        let h = await make(path: nil)
        #expect(h.asked.withLock { $0 }.isEmpty)
        let accounts = try #require(h.harnesses.state["accounts"]?.arrayValue)
        #expect(accounts.allSatisfy { $0["plan"] == .null })
    }

    @Test func onlyASignedInClaudeAiLoginNamesAPlan() {
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"team"}"#.utf8)) == "team")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","planTier":"max_20x"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","planTier":"max_5x"}"#.utf8)) == "max")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","planTier":"default_claude_max_20x"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","planTier":"ultra"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"max_20x"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"default_claude_ultra"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","rateLimitTier":"ultra"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"max_5x"}"#.utf8)) == "max")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}"#.utf8)) == "max")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","planTier":null,"rateLimitTier":"default_claude_max_20x"}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro","rateLimitTier":"default_claude_pro"}"#.utf8)) == "pro")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","claudeAiOauth":{"rateLimitTier":"default_claude_max_20x"}}"#.utf8)) == "ultra")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","claudeAiOauth":{"planTier":"max_5x"}}"#.utf8)) == "max")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"claude.ai","claudeAiOauth":{"subscriptionType":"pro"}}"#.utf8)) == "pro")
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"api_key","subscriptionType":"pro"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"api_key","subscriptionType":"max","planTier":"max_20x"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"api_key","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"api_key","claudeAiOauth":{"rateLimitTier":"default_claude_max_20x"}}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":false,"authMethod":"claude.ai","subscriptionType":"pro"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":false,"authMethod":"claude.ai","subscriptionType":"max","planTier":"max_20x"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":false,"authMethod":"claude.ai","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"authMethod":"api_key"}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data(#"{"loggedIn":true,"subscriptionType":null}"#.utf8)) == nil)
        #expect(ClaudeAuthStatus.plan(Data("not json".utf8)) == nil)
    }

    /// Overlapping Settings refreshes coalesce onto one in-flight `claude auth status` run instead
    /// of spawning duplicate CLI processes per login.
    @Test func overlappingRefreshesCoalesceClaudePlanReads() async throws {
        actor Gate {
            private var started = 0
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var accountsReads = 0
            private var accountsWaiters: [CheckedContinuation<Void, Never>] = []
            private var open = false
            private var passWaiters: [CheckedContinuation<Void, Never>] = []

            func recordAccounts() {
                accountsReads += 1
                if accountsReads >= 2 {
                    accountsWaiters.forEach { $0.resume() }
                    accountsWaiters.removeAll()
                }
            }

            func untilSecondAccounts() async {
                if accountsReads >= 2 { return }
                await withCheckedContinuation { accountsWaiters.append($0) }
            }

            func pass() async {
                started += 1
                if started >= 2 {
                    startWaiters.forEach { $0.resume() }
                    startWaiters.removeAll()
                }
                if open { return }
                await withCheckedContinuation { passWaiters.append($0) }
            }

            func untilBothStarted() async {
                if started >= 2 { return }
                await withCheckedContinuation { startWaiters.append($0) }
            }

            func release() {
                open = true
                passWaiters.forEach { $0.resume() }
                passWaiters.removeAll()
            }
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-claude-plan-coal-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let gate = Gate()
        let asked = OSAllocatedUnfairLock<[Asked]>(initialState: [])
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "claude", kind: "claude-stdio", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"claude","path":"/opt/homebrew/bin/claude"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, _ in
                if method == .accounts {
                    await gate.recordAccounts()
                    return Self.accountsReply
                }
                return Data("{}".utf8)
            },
            claudeStatus: { program, home in
                asked.withLock { $0.append(Asked(program: program, home: home)) }
                await gate.pass()
                let plan = home == nil ? "max" : "pro"
                return Data(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"\(plan)"}"#.utf8)
            },
            userHome: URL(fileURLWithPath: "/Users/alex", isDirectory: true))

        let first = Task { await harnesses.refresh() }
        await gate.untilBothStarted()
        let firstToken = try #require(harnesses.claudePlansInFlight?.id)
        let second = Task { await harnesses.refresh() }
        await gate.untilSecondAccounts()
        await Task.yield()
        #expect(harnesses.claudePlansInFlight?.id == firstToken)
        await gate.release()
        await first.value
        await second.value

        let allAsked = asked.withLock { $0 }
        #expect(allAsked.count == 2, "overlapping refreshes must share one claude auth status call per login")
        #expect(harnesses.claudePlans["claude-login"] == "max")
        #expect(harnesses.claudePlans["claude-2"] == "pro")
        #expect(harnesses.claudePlansInFlight == nil)
    }
}
