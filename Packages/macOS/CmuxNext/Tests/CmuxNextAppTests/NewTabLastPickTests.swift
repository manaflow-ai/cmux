@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
import Foundation
import Observation
import Testing

/// The model picked last outlives a relaunch (Leo 2026-10-11, found again on nightly-next
/// 2026-10-12): an agent page's own storage ends with the launch (its web view's store is not
/// persistent), so the page sends each pick to the app (`newTab.remember`) and the next New Tab
/// context carries it back.
@MainActor
struct NewTabLastPickTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func remember(_ model: AgentPaneModel, _ params: [String: Any]) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": "newTab.remember", "params": params]))
    }

    @Test func aPickReachesTheNextLaunchsNewTabContext() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "codex", "model": "gpt-6-astra", "folder": "/work/a"])
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5", "folder": "/work/b"])
        // An agent pick alone (the screen's harness row) keeps the models picked before it.
        _ = await Self.remember(model, ["agent": "claude"])

        // A relaunch: a new memory on the same defaults.
        let relaunched = NewTabChoiceMemory(defaults: defaults)
        #expect(relaunched.agent == "claude")
        let page = AgentPaneNewTab(kind: .agent, lastAgent: relaunched.agent, lastPicks: relaunched.picks)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        let picks = try #require(json["lastPicks"] as? [String: Any])
        #expect(picks["global"] as? [String: String] == ["harness": "claude", "model": "claude-opus-5-5"])
        #expect(picks["folders"] as? [[String: String]] == [
            ["folder": "/work/a", "harness": "codex", "model": "gpt-6-astra"],
            ["folder": "/work/b", "harness": "claude", "model": "claude-opus-5-5"],
        ])
    }

    /// Leaving a harness and coming back starts on the model it last ran: Claude Code on Opus, then
    /// OpenCode, then Claude Code again (an agent pick naming no model) is Opus, also after a relaunch.
    @Test func comingBackToAHarnessKeepsItsModel() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5", "folder": "/work/a"])
        _ = await Self.remember(model, ["agent": "opencode", "model": "openrouter/kimi-k3", "folder": "/work/a"])
        _ = await Self.remember(model, ["agent": "claude", "folder": "/work/a"])

        let relaunched = NewTabChoiceMemory(defaults: defaults)
        let picks = try #require(relaunched.picks)
        #expect(picks.global == .init(harness: "claude", model: "claude-opus-5-5"))
        #expect(picks.lastModel(harness: "opencode", folder: "/work/a") == "openrouter/kimi-k3")
        #expect(picks.harnesses == [
            .init(harness: "opencode", model: "openrouter/kimi-k3"),
            .init(harness: "claude", model: "claude-opus-5-5"),
        ])
    }

    /// A started chat's pick (`scope: "harness"`, cmux#74125) is its harness's own last choice: the harness
    /// comes back on it after a relaunch, and the New Tab's agent and picks stay as they were.
    @Test func aStartedChatsPickIsItsHarnesssOnly() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-sonnet-5-5", "folder": "/work/a"])
        _ = await Self.remember(model, ["agent": "claude-sr2", "model": "claude-opus-5-5", "scope": "harness"])
        _ = await Self.remember(model, ["agent": "agy", "model": "gemini-4-pro", "scope": "harness"])
        // An account row names no model: the harness keeps the model last picked on it.
        _ = await Self.remember(model, ["agent": "claude-sr2", "scope": "harness"])

        let relaunched = NewTabChoiceMemory(defaults: defaults)
        #expect(relaunched.agent == "claude")
        let picks = try #require(relaunched.picks)
        #expect(picks.global == .init(harness: "claude", model: "claude-sonnet-5-5"))
        #expect(picks.folders == [.init(folder: "/work/a", harness: "claude", model: "claude-sonnet-5-5")])
        #expect(picks.harnesses == [
            .init(harness: "claude", model: "claude-sonnet-5-5"),
            .init(harness: "agy", model: "gemini-4-pro"),
            .init(harness: "claude-sr2", model: "claude-opus-5-5"),
        ])
    }

    /// A copy saved before per-harness models existed still decodes.
    @Test func anOlderCopyWithoutHarnessesDecodes() throws {
        let json = #"{"global":{"harness":"codex","model":"gpt-6-astra"},"folders":[]}"#
        let picks = try JSONDecoder().decode(AgentPaneLastPicks.self, from: Data(json.utf8))
        #expect(picks.global == .init(harness: "codex", model: "gpt-6-astra"))
        #expect(picks.harnesses.isEmpty)
    }

    /// Cloud keeps its own last pick, apart from this Mac's (Austin, 2026-11-27: "We should store a state for
    /// the local models and a different state for the cloud+autocloud"): a pick sent with `place: "cloud"`
    /// changes neither this Mac's last agent nor its picks, outlives a relaunch, and rides in `lastPicks.cloud`.
    @Test func aCloudPickIsKeptApartFromThisMacsPick() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5", "folder": "/work/a"])
        _ = await Self.remember(model, ["agent": "codex", "model": "gpt-6-astra", "place": "cloud"])
        // A Cloud pick naming no model keeps Cloud's model on that agent.
        _ = await Self.remember(model, ["agent": "codex", "place": "cloud"])

        let relaunched = NewTabChoiceMemory(defaults: defaults)
        #expect(relaunched.agent == "claude")
        #expect(relaunched.picks?.global == .init(harness: "claude", model: "claude-opus-5-5"))
        #expect(relaunched.picks?.folders == [.init(folder: "/work/a", harness: "claude", model: "claude-opus-5-5")])
        #expect(relaunched.picks?.cloud == .init(harness: "codex", model: "gpt-6-astra"))
        let page = AgentPaneNewTab(kind: .agent, lastAgent: relaunched.agent, lastPicks: relaunched.picks)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        let picks = try #require(json["lastPicks"] as? [String: Any])
        #expect(picks["cloud"] as? [String: String] == ["harness": "codex", "model": "gpt-6-astra"])

        // A picks blob kept before Cloud had its own decodes with none.
        let old = #"{"global":{"harness":"claude","model":"default"},"folders":[]}"#
        let decoded = try JSONDecoder().decode(AgentPaneLastPicks.self, from: Data(old.utf8))
        #expect(decoded.cloud == nil)
    }

    /// Cloud's pick carries its level (model-picker-local-cloud-state): a level comes back with its model,
    /// a model pick on the same agent keeps it, another agent drops it, and `newTab.cloudPick` answers the
    /// whole pick for a chat page with no New Tab context. This Mac's pick carries none.
    @Test func cloudsPickKeepsItsLevelAndAnswersAChatPage() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        model.cloudAgentPick = { memory.cloudAgent }
        model.cloudPick = { nil }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5", "effort": "low"])
        _ = await Self.remember(model, ["agent": "codex", "model": "gpt-6.1-sol", "effort": "high", "place": "cloud"])
        #expect(memory.picks?.global == .init(harness: "claude", model: "claude-opus-5-5"))
        #expect(memory.cloudAgent == .init(harness: "codex", model: "gpt-6.1-sol", effort: "high"))
        // A model pick on the same agent keeps the level.
        _ = await Self.remember(model, ["agent": "codex", "model": "gpt-6.2-sol", "place": "cloud"])
        #expect(memory.cloudAgent == .init(harness: "codex", model: "gpt-6.2-sol", effort: "high"))

        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "newTab.cloudPick", "params": [String: Any]()]))
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["cloudAgent"] as? [String: String] == ["harness": "codex", "model": "gpt-6.2-sol", "effort": "high"])

        // Another agent names its own level or none.
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-sonnet-5-5", "place": "cloud"])
        #expect(memory.cloudAgent == .init(harness: "claude", model: "claude-sonnet-5-5"))
        #expect(memory.picks?.global == .init(harness: "claude", model: "claude-opus-5-5"))
    }

    /// The permission mode picked for a new chat outlives a relaunch (Austin, 2026-12-01: Cloud came back on
    /// Auto, not the Bypass permissions picked last): the page sends each pick as `newChatMode`, which
    /// changes no agent or model pick, a forget drops only the mode it names, and the New Tab context
    /// (`lastPicks.newChatModes`) and a chat page's `newTab.cloudPick` carry the buckets back.
    @Test func aNewChatModePickOutlivesARelaunch() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5"])
        _ = await Self.remember(model, ["newChatMode": ["bucket": "cloud", "harness": "claude", "mode": "bypassPermissions"]])
        _ = await Self.remember(model, ["newChatMode": ["bucket": "local", "harness": "claude", "mode": "plan"]])
        _ = await Self.remember(model, ["newChatMode": ["bucket": "local", "harness": "codex", "mode": "read-only"]])
        // A forget of another mode leaves the pick; a forget of the pick drops it.
        _ = await Self.remember(model, ["newChatMode": ["bucket": "local", "harness": "claude", "mode": "default", "forget": true]])
        _ = await Self.remember(model, ["newChatMode": ["bucket": "local", "harness": "codex", "mode": "read-only", "forget": true]])
        // Unknown buckets and empty ids are refused.
        _ = await Self.remember(model, ["newChatMode": ["bucket": "elsewhere", "harness": "claude", "mode": "plan"]])
        _ = await Self.remember(model, ["newChatMode": ["bucket": "cloud", "harness": "", "mode": "plan"]])

        let relaunched = NewTabChoiceMemory(defaults: defaults)
        #expect(relaunched.newChatModes == ["cloud": ["claude": "bypassPermissions"], "local": ["claude": "plan"]])
        #expect(relaunched.agent == "claude")
        #expect(relaunched.picks?.global == .init(harness: "claude", model: "claude-opus-5-5"))

        let page = AgentPaneNewTab(kind: .agent, lastAgent: relaunched.agent, lastPicks: relaunched.picks)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        let picks = try #require(json["lastPicks"] as? [String: Any])
        #expect(picks["newChatModes"] as? [String: [String: String]] == ["cloud": ["claude": "bypassPermissions"], "local": ["claude": "plan"]])

        model.newChatModes = { relaunched.newChatModes }
        model.cloudAgentPick = { nil }
        model.cloudPick = { nil }
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "newTab.cloudPick", "params": [String: Any]()]))
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["newChatModes"] as? [String: [String: String]] == ["cloud": ["claude": "bypassPermissions"], "local": ["claude": "plan"]])

        // A blob from a build that kept no modes still decodes.
        let old = try JSONDecoder().decode(AgentPaneLastPicks.self, from: Data(#"{"folders":[]}"#.utf8))
        #expect(old.newChatModes == nil)
    }

    /// A GitHub repository added as a project stays in the folder menu's recent list after a relaunch: the page
    /// sends each add as `addedRepo` (addedRepos.ts), which changes no agent pick, and the New Tab context
    /// (`lastPicks.addedRepos`) and a chat page's `newTab.cloudPick` carry the list back, newest first.
    @Test func anAddedGitHubRepositoryOutlivesARelaunch() async throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5"])
        _ = await Self.remember(model, ["addedRepo": ["fullName": "austin/older", "private": false, "at": 1_000]])
        _ = await Self.remember(model, ["addedRepo": ["fullName": "austin/new-thing", "private": true, "at": 2_000]])
        // Picked again later: it moves to the front. An older add arriving late never moves it back.
        _ = await Self.remember(model, ["addedRepo": ["fullName": "Austin/Older", "private": false, "at": 3_000]])
        _ = await Self.remember(model, ["addedRepo": ["fullName": "austin/older", "private": false, "at": 500]])
        // Not a repository name: refused.
        _ = await Self.remember(model, ["addedRepo": ["fullName": "no-slash", "private": false, "at": 4_000]])
        _ = await Self.remember(model, ["addedRepo": ["fullName": "a/b c", "private": false, "at": 4_000]])

        let relaunched = NewTabChoiceMemory(defaults: defaults)
        let expected: [AgentPaneLastPicks.AddedRepo] = [
            .init(fullName: "Austin/Older", isPrivate: false, at: 3_000),
            .init(fullName: "austin/new-thing", isPrivate: true, at: 2_000),
        ]
        #expect(relaunched.addedRepos == expected)
        #expect(relaunched.picks?.global == .init(harness: "claude", model: "claude-opus-5-5"))

        let page = AgentPaneNewTab(kind: .agent, lastAgent: relaunched.agent, lastPicks: relaunched.picks)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        let picks = try #require(json["lastPicks"] as? [String: Any])
        let sent = try #require(picks["addedRepos"] as? [[String: Any]])
        #expect(sent.map { $0["fullName"] as? String } == ["Austin/Older", "austin/new-thing"])
        #expect(sent.map { $0["private"] as? Bool } == [false, true])

        model.addedRepos = { relaunched.addedRepos }
        model.newChatModes = { nil }
        model.cloudAgentPick = { nil }
        model.cloudPick = { nil }
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "newTab.cloudPick", "params": [String: Any]()]))
        let value = try #require(reply["value"] as? [String: Any])
        let replied = try #require(value["addedRepos"] as? [[String: Any]])
        #expect(replied.map { $0["fullName"] as? String } == ["Austin/Older", "austin/new-thing"])
        #expect(replied.map { ($0["at"] as? NSNumber)?.doubleValue } == [3_000, 2_000])

        // A blob from a build that kept no repositories still decodes.
        let old = try JSONDecoder().decode(AgentPaneLastPicks.self, from: Data(#"{"folders":[]}"#.utf8))
        #expect(old.addedRepos == nil)
    }

    /// Every harness pick is the next New Tab's: one on the agent's own default model and one that
    /// names no model replace an older harness and model picked before them (a subrouter Claude
    /// profile came back as plain Claude Code on Cmd-N).
    @Test func aDefaultOrModellessHarnessPickReplacesTheOlderPick() throws {
        let suite = "NewTabLastPickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        memory.remember(AgentPaneRememberedPick(agent: "claude", model: "claude-opus-5-5", folder: "/work/a"))
        memory.remember(AgentPaneRememberedPick(agent: "claude-sr-internal", model: "default", folder: "/work/a"))
        #expect(memory.picks?.global == .init(harness: "claude-sr-internal", model: "default"))
        #expect(memory.picks?.folders.last == .init(folder: "/work/a", harness: "claude-sr-internal", model: "default"))

        memory.remember(AgentPaneRememberedPick(agent: "claude", model: "claude-opus-5-5"))
        memory.remember(AgentPaneRememberedPick(agent: "codex"))
        #expect(memory.agent == "codex")
        #expect(memory.picks?.global == .init(harness: "codex", model: "default"))
        // An agent pick naming no model keeps the last pick's model while it is on that agent.
        memory.remember(AgentPaneRememberedPick(agent: "claude-sr-internal", model: "claude-opus-5-5", folder: "/work/a"))
        memory.remember(AgentPaneRememberedPick(agent: "claude-sr-internal", folder: "/work/a"))
        #expect(memory.picks?.global == .init(harness: "claude-sr-internal", model: "claude-opus-5-5"))
    }
}

/// The iPhone host follows the last picks (``NewTabChoiceMemory`` is observable through its
/// revision), so a pick made on this Mac reaches acpmux and a phone's New Agent Chat.
@MainActor
struct NewTabChoiceMemoryObservationTests {
    @Test func aRememberedPickNotifiesAnObserverOfThePicks() throws {
        let suite = "NewTabChoiceMemoryObservationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults)
        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = memory.picks
            _ = memory.agent
        } onChange: {
            changed = true
        }
        memory.remember(AgentPaneRememberedPick(agent: "codex", model: "gpt-5.5", folder: "/work/a"))
        #expect(changed)
        #expect(memory.picks?.global == .init(harness: "codex", model: "gpt-5.5"))
    }
}
