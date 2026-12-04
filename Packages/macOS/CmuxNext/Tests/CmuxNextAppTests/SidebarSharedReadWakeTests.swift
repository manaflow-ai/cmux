import CmuxNextAgentActivity
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp

/// 2026-12-03: in a session of about 1,200 workspaces the sidebar row feed's flush was a quarter of the main thread's
/// busy time. A row's mapping that reads a value every row shares (a dictionary, a set) is woken by every write of it,
/// so one change maps every row that read it again. Each agent row read the Priority view's marks whole (its Done pill)
/// and every Chief's participant (its Chief avatar): one Mark Read, or one Chief starting, mapped every agent row.
///
/// The rows read those through the feed's shared inputs (`SidebarRowFeed.sharedInput`): one key per row. This counts
/// what one such change costs in sessions of 200 and 1,200 agent workspaces, through the feed and the lane status
/// mapping the app's sidebar uses (`SidebarLaneStatus.applying`, as `laneRowSource` composes it), its frame run by
/// hand: the rows invalidated (`row_invalidations`), the rows mapped again (`row_maps`) and the observation wakes
/// (`ObservationWakes`). Each is the same in both sizes: one row for a change of one key, none for a change of no key.
/// Prints one `SIDEBAR-SHARED-READ` line per change and size.
@MainActor @Suite(.serialized) struct SidebarSharedReadWakeTests {
    static let host = "install:shared-read-wakes"
    static let sizes = [200, 1_200]
    /// The workspace each change is about.
    static let acted = 7

    struct Cost: Equatable, CustomStringConvertible {
        var invalidated = 0, mapped = 0, wakes = 0
        var description: String { "invalidated \(invalidated) mapped \(mapped) wakes \(wakes)" }
    }

    @MainActor final class Fixture {
        let store = DaemonStore(), turns = AgentTurnStateStore(), lanes = AgentLaneStore(), chiefLanes = AgentLaneStore()
        let marks = AgentPriorityMarks(defaults: nil)
        final class Pending { var work: [@MainActor @Sendable () -> Void] = [] }
        let pending = Pending()
        let feed: SidebarRowFeed
        /// The rows the feed mapped last, by title ("Agent workspace i").
        private(set) var rows: [String: SidebarWorkspace] = [:]

        let count: Int

        /// The daemon's tree: workspace i holds one agent chat (session `s-i`); `titles` names chats by index.
        static func tree(count: Int, titles: [Int: String] = [:]) -> DaemonTree {
            DaemonTree(workspaces: (0..<count).map { i in
                let id = UInt64(i + 1)
                var tab = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, cwd: nil)
                tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: SidebarSharedReadWakeTests.host, session: "s-\(i)", harness: "claude"))
                if let title = titles[i] { tab.title = title }
                let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [tab])
                let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
                return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "Agent workspace \(i)", screens: [screen])
            })
        }

        /// Lane `i`: idle with a finished turn nobody has seen (the Done pill), or working.
        static func lane(_ i: Int, working: Bool = false) -> AgentActivityLane {
            AgentActivityLane(id: "s-\(i)", name: "s-\(i)", title: "Agent \(i)", peer: nil, parent: "kids-\(i)",
                              state: working ? .working : .idle, since: Date(timeIntervalSince1970: 1_000), error: nil, harness: "claude",
                              unread: true)
        }

        /// `count` workspaces, each with one agent chat (session `s-i`) whose lane finished a turn nobody has seen
        /// (its row shows the Done pill), each chat a subagent of its own Chief key (`kids-i`) that no Chief owns yet.
        init(count: Int) {
            self.count = count
            TunableStore.shared.activate(file: nil)
            TunableStore.shared.register(SidebarTunables.all)
            var all: [String: AgentActivityLane] = [:]
            for i in 0..<count { all["s-\(i)"] = Self.lane(i) }
            store.apply(snapshot: Self.tree(count: count))
            turns.localHost = SidebarSharedReadWakeTests.host
            lanes.lanes = all
            feed = SidebarRowFeed(schedule: { [pending] in pending.work.append($0) })
            feed.onChange = { [unowned self] changed in for row in changed { self.rows[row.title] = row } }
            let source = SidebarLaneStatus.applying(feed.rowSource, lanes: lanes, turns: turns, marks: marks, chiefLanes: chiefLanes,
                                                    chiefAvatar: { .text($0) }, shared: feed)
            feed.beginPass(inputs: 0)
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            for row in feed.fill(SidebarMapping.shared.sections(store.sidebarSections, machine: machine, rowSource: source)).flatMap(\.workspaces) {
                rows[row.title] = row
            }
            frame()
        }

        /// One display frame: the feed's flush reads its changed shared inputs, then maps its dirty rows.
        func frame() {
            let work = pending.work
            pending.work.removeAll()
            work.forEach { $0() }
        }

        /// What `change` and the frame after it cost: the counters (``SidebarView/perfCounters(reset:)``), the wakes, and
        /// the observation registrations the row mappings armed.
        func counted(_ change: () -> Void) -> (counters: [String: Int], wakes: Int, registrations: Int) {
            frame()
            _ = SidebarView.perfCounters(reset: true)
            let wakes = ObservationWakes(), registrations = feed.registrations
            ObservationWakes.$current.withValue(wakes) {
                change()
                frame()
            }
            return (SidebarView.perfCounters(reset: true), wakes.count, feed.registrations - registrations)
        }

        /// What `change` and the frame after it cost the sidebar rows.
        func cost(_ change: () -> Void) -> Cost {
            let run = counted(change)
            return Cost(invalidated: run.counters["row_invalidations"] ?? 0, mapped: run.counters["row_maps"] ?? 0, wakes: run.wakes)
        }

        func row(_ i: Int) -> SidebarWorkspace? { rows["Agent workspace \(i)"] }
    }

    /// Runs `change` on a fixture of each size and returns each size's cost; `check` reads the fixture after it.
    static func costs(_ name: String, _ change: (Fixture) -> Void, check: (Fixture) -> Void = { _ in }) -> [Int: Cost] {
        var costs: [Int: Cost] = [:]
        for size in sizes {
            let fixture = Fixture(count: size)
            defer { fixture.feed.reset() }
            costs[size] = fixture.cost { change(fixture) }
            check(fixture)
            print("SIDEBAR-SHARED-READ \(name) n=\(size) | \(costs[size] ?? Cost())")
        }
        return costs
    }

    /// One Mark Read hides that chat's Done pill and maps its row only.
    @Test(.timeLimit(.minutes(3)))
    func oneMarkReadMapsOnlyItsRow() throws {
        let costs = Self.costs("mark-read", { fixture in
            #expect(fixture.row(Self.acted)?.agentDone == true, "fixture: the chat's row shows no Done pill before the mark")
            guard let lane = fixture.lanes.lane("s-\(Self.acted)") else {
                Issue.record("fixture: no lane s-\(Self.acted)")
                return
            }
            fixture.marks.markRead(lane)
        }, check: { fixture in
            #expect(fixture.row(Self.acted)?.agentDone == false, "the marked chat's row still shows its Done pill")
            #expect(fixture.row(Self.acted + 1)?.agentDone == true, "a chat that was not marked lost its Done pill")
        })
        for (size, cost) in costs {
            #expect(cost.invalidated == 1 && cost.mapped == 1, "one Mark Read with \(size) agent rows: \(cost)")
        }
        #expect(costs[Self.sizes[0]] == costs[Self.sizes[1]], "one Mark Read costs more with more rows: \(costs)")
    }

    /// A mark that is not a read mark (the Priority view folded) maps no row.
    @Test(.timeLimit(.minutes(3)))
    func aMarkNoRowShowsMapsNoRow() throws {
        let costs = Self.costs("collapse", { $0.marks.setCollapsed(true) })
        for (size, cost) in costs {
            #expect(cost.invalidated == 0 && cost.mapped == 0, "folding the Priority view with \(size) agent rows: \(cost)")
        }
        #expect(costs[Self.sizes[0]] == costs[Self.sizes[1]], "folding the Priority view costs more with more rows: \(costs)")
    }

    /// One agent that starts working changes its own row's status and maps no other row.
    @Test(.timeLimit(.minutes(3)))
    func oneAgentStartingWorkMapsOnlyItsRow() throws {
        let costs = Self.costs("status", { fixture in
            fixture.lanes.set("s-\(Self.acted)", AgentActivityLane(
                id: "s-\(Self.acted)", name: "s-\(Self.acted)", title: "Agent \(Self.acted)", peer: nil, parent: "kids-\(Self.acted)",
                state: .working, since: Date(timeIntervalSince1970: 2_000), error: nil, harness: "claude"))
        }, check: { fixture in
            #expect(fixture.row(Self.acted)?.agentDone == false, "the working chat's row still shows its Done pill")
        })
        for (size, cost) in costs {
            #expect(cost.invalidated == 1 && cost.mapped == 1, "one agent starting work with \(size) agent rows: \(cost)")
        }
        #expect(costs[Self.sizes[0]] == costs[Self.sizes[1]], "one agent starting work costs more with more rows: \(costs)")
    }

    /// A Chief that starts owning one chat's subagents puts its avatar on that chat's row and maps no other row.
    @Test(.timeLimit(.minutes(3)))
    func aChiefOwningOneChatMapsOnlyItsRow() throws {
        let costs = Self.costs("chief", { fixture in
            fixture.lanes.set("chief-\(Self.acted)", AgentActivityLane(
                id: "chief-\(Self.acted)", name: "chief-\(Self.acted)", title: "Chief", peer: nil, parent: nil, state: .idle, since: nil,
                error: nil, chiefChildren: "kids-\(Self.acted)", chiefParticipant: "agent_seven"))
        }, check: { fixture in
            #expect(fixture.row(Self.acted)?.chiefAvatar == .text("agent_seven"), "the owned chat's row has no Chief avatar")
        })
        for (size, cost) in costs {
            #expect(cost.invalidated == 1 && cost.mapped == 1, "one Chief starting with \(size) agent rows: \(cost)")
        }
        #expect(costs[Self.sizes[0]] == costs[Self.sizes[1]], "one Chief starting costs more with more rows: \(costs)")
    }
}
