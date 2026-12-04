import Foundation
import Testing
@testable import CmuxMobileModel

/// The phone's mock Codex fleet (Settings > Developer > Stress): what it seeds, how a tick moves a
/// row, and that Clear removes only its own rows.
@MainActor
@Suite struct StressMockPlanTests {
    @Test func fiveHundredRowsOverTwoMacsAndGroupsWithLooseRows() {
        let rows = StressMockPlan.workspaces(count: 500, groups: 6, seed: 1)
        #expect(rows.count == 500)
        #expect(Set(rows.map(\.id)).count == 500)
        #expect(rows.allSatisfy { StressMockPlan.isSeeded($0.id) && $0.tabs.first?.harness == "codex-mock" })
        #expect(Set(rows.map(\.macID)) == ["mac-studio", "mbp"])
        #expect(rows.filter { $0.group == nil }.count == 50)
        for mac in ["mac-studio", "mbp"] {
            let groups = Set(rows.filter { $0.macID == mac }.compactMap { $0.group?.name })
            #expect(groups.count == 6, "\(mac): \(groups)")
        }
        #expect(rows.contains { $0.isWorking } && rows.contains { $0.needsAttention } && rows.contains { !$0.isWorking })
    }

    @Test func countIsClampedAndRepeatable() {
        #expect(StressMockPlan.workspaces(count: 99_999).count == StressMockPlan.maxCount)
        #expect(StressMockPlan.workspaces(count: -3).isEmpty)
        let now = Date(timeIntervalSince1970: 5_000)
        #expect(StressMockPlan.workspaces(count: 40, seed: 9, now: now) == StressMockPlan.workspaces(count: 40, seed: 9, now: now))
        #expect(StressMockPlan.workspaces(count: 40, seed: 9, now: now) != StressMockPlan.workspaces(count: 40, seed: 10, now: now))
    }

    @Test func aTickWalksIdleWorkingWaitingAndBack() {
        var rng = StressRandom(seed: 3)
        var row = StressMockPlan.workspaces(count: 1, seed: 1)[0]
        row.tabs[0].agentStatus = nil
        var seen: Set<String> = []
        let now = Date(timeIntervalSince1970: 1_000)
        for _ in 0..<200 {
            row = StressMockPlan.tick(row, rng: &rng, now: now)
            seen.insert(row.tabs[0].agentStatus?.rawValue ?? "idle")
            #expect(row.isWorking == (row.tabs[0].agentStatus == .working))
            #expect(row.needsAttention == (row.tabs[0].agentStatus == .waiting))
            #expect(row.lastActivityAt == now)
        }
        #expect(seen == ["idle", "working", "waiting"])
    }

    @Test func seedStepAndClearTouchOnlySeededRows() {
        let mine = Workspace(id: "ws-own", macID: "mac-studio", title: "own", directory: "~", tabs: [], lastActivityAt: Date())
        let store = AppStore(teams: [Team(id: "t", name: "T", macs: [MacDevice(id: "mac-studio", name: "Mac", isOnline: true)])],
                             activeTeamID: "t", workspaces: [mine], feed: [])
        let fleet = StressMockFleet()
        fleet.setRate(0)
        fleet.seed(500, into: store)
        #expect(store.workspaces.count == 501)
        let before = store.workspaces
        for _ in 0..<50 { fleet.step() }
        #expect(fleet.ticks == 50)
        #expect(store.workspaces != before)
        #expect(store.workspaces.first { $0.id == "ws-own" } == mine)
        fleet.seed(20, into: store)
        #expect(store.workspaces.count == 21)
        fleet.clear()
        #expect(store.workspaces == [mine])
        #expect(fleet.seeded == 0)
    }

    @Test func theSwitchIsOffByDefault() throws {
        let defaults = try #require(UserDefaults(suiteName: "stress-mock-\(UUID().uuidString)"))
        #expect(!StressMockFleet.enabled(defaults))
        #expect(DevSwitches.named("stress.mockAgents")?.defaultValue == "off")
        DevSwitches.apply(.set(name: "stress.mockAgents", value: "on"), to: defaults)
        #expect(StressMockFleet.enabled(defaults))
    }

    @Test func harnessNames() {
        #expect(HarnessName.display("codex-mock") == "Codex (mock)")
        #expect(HarnessName.display("codex-sr") == "Codex")
        #expect(HarnessName.display("codex") == "Codex")
        #expect(HarnessName.display("claude-cr") == "Claude (CodeRouter)")
        #expect(HarnessName.display("gemini") == "Gemini")
        #expect(HarnessName.display("") == nil)
        #expect(HarnessName.family(of: "codex-mock") == "codex")
        #expect(HarnessName.family(of: "cmux") == "claude")
        let tab = WorkspaceTab(id: "t", kind: .agent, title: "x", harness: "codex-mock")
        #expect(tab.agentName == "Codex (mock)")
    }
}
