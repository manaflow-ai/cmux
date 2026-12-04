import Foundation
import Testing
@testable import CmuxMobileModel

/// The phone's stress fleet (Settings > Developer > Stress): what it seeds, how a tick moves a
/// row, and that Clear removes only its own rows.
@MainActor
@Suite struct StressMockPlanTests {
    @Test func fiveHundredRowsOverTwoMacsAndGroupsWithLooseRows() {
        let rows = StressMockPlan.workspaces(count: 500, groups: 6, seed: 1)
        #expect(rows.count == 500)
        #expect(Set(rows.map(\.id)).count == 500)
        #expect(rows.allSatisfy { StressMockPlan.isSeeded($0.id) && $0.tabs.first?.harness == "codex" })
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

    /// A seeded tab is a Mac's Codex tab: the harness, name and branch a person sees say nothing
    /// of a stress run (Aziz, 2026-12-03: the GUI cannot tell a real Codex from the fake one).
    @Test func seededTabsReadAsCodexTabs() throws {
        let rows = StressMockPlan.workspaces(count: 60, seed: 3)
        for row in rows {
            let tab = try #require(row.tabs.first)
            #expect(tab.harness == "codex" && tab.title == "Codex" && tab.agentName == "Codex")
            let shown = [tab.title, tab.subtitle ?? "", row.title, row.branch ?? "", row.directory, row.group?.name ?? ""]
            #expect(!shown.joined(separator: " ").lowercased().contains("mock"), "\(shown)")
        }
    }

    @Test func aSeededTabsSessionMapsBothWays() throws {
        let session = try #require(StressMockPlan.sessionID(forTab: "t-stress-42"))
        #expect(session.count == 36 && session.split(separator: "-").count == 5, "uuid-shaped, as acpmux names a chat")
        #expect(StressMockPlan.tabID(forSession: session) == "t-stress-42")
        #expect(StressMockPlan.sessionID(forTab: "s12") == nil)
        #expect(StressMockPlan.tabID(forSession: "019a3f2e-0000-7000-8000-000000000001") == nil)
    }

    /// The stress peer's turn moves its row as a Mac's tree reports its agent, and the random ticks
    /// leave an open chat's row to it.
    @Test func aChatsTurnMovesItsRow() {
        let store = AppStore(teams: [Team(id: "t", name: "T", macs: [MacDevice(id: "mac-studio", name: "Mac", isOnline: true)])],
                             activeTeamID: "t", workspaces: [], feed: [])
        let fleet = StressMockFleet()
        var told: [[Workspace]] = []
        fleet.onSeed = { told.append($0) }
        fleet.setRate(0)
        fleet.seed(12, into: store)
        #expect(told.count == 1 && told[0].count == 12)
        let row = store.workspaces.first { StressMockPlan.isSeeded($0.id) }!
        let tab = row.tabs[0].id
        fleet.chatDriven.insert(tab)
        fleet.chatStatus(tabID: tab, status: .waiting)
        var now = store.workspaces.first { $0.id == row.id }!
        #expect(now.needsAttention && now.tabs[0].agentStatus == .waiting && now.tabs[0].waitingFor == .permission)
        fleet.chatStatus(tabID: tab, status: .working)
        fleet.chatStatus(tabID: tab, status: nil)
        now = store.workspaces.first { $0.id == row.id }!
        #expect(!now.isWorking && !now.needsAttention && now.hasUnread && now.tabs[0].agentStatus == nil)
        for _ in 0..<200 { fleet.step() }
        #expect(store.workspaces.first { $0.id == row.id }?.tabs[0].agentStatus == nil, "an open chat's row is its own")
        fleet.clear()
        #expect(told.last?.isEmpty == true && fleet.chatDriven.isEmpty)
    }
}
