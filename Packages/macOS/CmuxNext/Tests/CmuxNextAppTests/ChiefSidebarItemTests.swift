import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextDesign
import Foundation
@testable import CmuxNextApp
@testable import CmuxNextSidebar
import Testing

/// Leo 2026-10-20: an optional Chief item in the sidebar (off by default, placed like any item)
/// that tells the truth about the Chief (needs you while a turn waits on a permission, working
/// while one runs, else idle), with its subagents under it. Folded, the list hides idle
/// subagents, never an active one.
@MainActor
struct ChiefSidebarItemTests {
    static func lane(_ name: String, _ state: AgentActivityLane.State, title: String? = nil) -> AgentActivityLane {
        AgentActivityLane(id: "id-" + name, name: name, title: title ?? name, peer: nil, parent: "optchat-chief:6b68ac4a",
                          state: state, since: nil, error: nil, harness: "claude")
    }

    static func status(_ lanes: [AgentActivityLane]) -> StatusIndicatorState {
        SidebarTransientItem.chiefStatus(lanes: lanes).activity
    }

    static func rows(_ lanes: [AgentActivityLane], showsIdle: Bool = false) -> [SidebarTransientItem] {
        SidebarTransientItem.chiefSubagents(lanes: lanes, showsIdle: showsIdle)
    }

    static let chiefItem = LayoutItem(id: LayoutItemID("itm_chief"), ref: .builtIn(.chief))

    static func placed(_ items: [LayoutItem], transient: [SidebarTransientItem]) -> [String] {
        let model = SidebarModel()
        model.transientTopItems = transient
        let section = LayoutSection(id: LayoutSectionID("sec_top"), showsTitle: false, region: .top, look: .builtIn, items: items)
        return model.placingTransientItems(in: [section]).flatMap(\.items).map(\.id.rawValue)
    }

    @Test func aTurnWaitingOnAPermissionReadsAsNeedsYouOverWorking() {
        #expect(Self.status([Self.lane("optchat-6b68ac4a-190", .working), Self.lane("optchat-6b68ac4a-191", .input)]) == .waiting)
        #expect(Self.status([Self.lane("optchat-6b68ac4a-190", .working)]) == .working)
    }

    @Test func idleWithNoTurnsAndOnlyTheNewestTurnsFailureShows() {
        #expect(Self.status([]) == .idle)
        #expect(Self.status([Self.lane("optchat-6b68ac4a-9", .failed), Self.lane("optchat-6b68ac4a-10", .idle)]) == .idle)
        #expect(Self.status([Self.lane("optchat-6b68ac4a-9", .idle), Self.lane("optchat-6b68ac4a-10", .failed)]) == .error)
    }

    // Count the actual lane reads, independent of machine speed and compiler timings.
    private nonisolated final class LaneReads { var count = 0 }
    private nonisolated struct CountedLanes: Collection {
        let lanes: [AgentActivityLane]
        let reads: LaneReads
        var startIndex: Int { lanes.startIndex }
        var endIndex: Int { lanes.endIndex }
        func index(after i: Int) -> Int { lanes.index(after: i) }
        subscript(i: Int) -> AgentActivityLane {
            reads.count += 1
            return lanes[i]
        }
    }

    @Test func chiefStatusVisitsEachLaneOnce() {
        let lanes = (0..<10_000).map { i in
            Self.lane(i % 100 == 0 ? "optchat-home-\(i)" : "ordinary-agent-\(i)", i % 29 == 0 ? .failed : .idle)
        }
        let reads = LaneReads()
        let status = SidebarTransientItem.chiefStatus(lanes: CountedLanes(lanes: lanes, reads: reads))
        #expect(status.activity == .idle)
        #expect(status.badge == nil)
        #expect(reads.count == lanes.count)
    }

    @Test func chiefStatusMatchesPriorAggregation() {
        // Include equal turn numbers, a deduped name, a missing turn number, non-Chief
        // sessions, and both active and ended subagents. The old two-pass expression is the oracle.
        let names = ["optchat-home-0", "optchat-home-9", "optchat-home-9-2", "optchat--2",
                     "optchat-sub-home-a1", "optchat-compact-home-3", "ordinary-agent"]
        let states: [AgentActivityLane.State] = [.working, .input, .failed, .lost, .idle]
        let pool = names.flatMap { name in states.map { Self.lane(name, $0) } }
        for first in pool {
            for second in pool {
                let lanes = [first, second]
                let turns = lanes.filter { ChiefSessionRole(name: $0.name) == .turn }
                let attention = lanes.count(where: { ChiefSessionRole(name: $0.name) == .subagent && $0.state == .input })
                let actual = SidebarTransientItem.chiefStatus(lanes: lanes)
                #expect(actual.activity == SidebarTransientItem.chiefActivity(turns: turns))
                #expect(actual.badge == (attention > 0 ? attention : nil))
            }
        }
    }

    @Test func compactorsAndSubagentsAreNotTheChiefsTurns() {
        let status = SidebarTransientItem.chiefStatus(lanes: [Self.lane("optchat-compact-6b68ac4a-3", .working),
                                                              Self.lane("optchat-sub-6b68ac4a-a2", .input)])
        #expect(status.activity == .idle)
        // The waiting subagent counts on the item instead.
        #expect(status.badge == 1)
    }

    /// cmux#65795: an October subagent whose resumed turn failed, and a fork of it made later, sat under the Chief with
    /// red marks and a "2" badge. A dead subagent (failed or lost, however new) never draws under the Chief, folded or
    /// not, and counts on no badge; the Chief pane's Subagents menu still lists it with its error.
    @Test func deadSubagentsNeverDrawUnderTheChiefAndCountOnNoBadge() {
        func sub(_ name: String, _ state: AgentActivityLane.State, _ title: String) -> AgentActivityLane {
            AgentActivityLane(id: "id-" + name, name: name, title: title, peer: nil, parent: "optchat-chief:b902d10e",
                              state: state, since: Date(), error: state == .failed ? "Failed to authenticate" : nil, harness: "claude",
                              createdAt: Date())
        }
        let lanes = [sub("optchat-sub-b902d10e-a18", .failed, "Fix agent split layouts"),
                     sub("optchat-sub-b902d10e-a18-fork", .failed, "Fix agent split layouts (fork)"),
                     sub("optchat-sub-b902d10e-a19", .lost, "Lost one"),
                     sub("optchat-sub-b902d10e-a20", .working, "Working one"),
                     sub("optchat-sub-b902d10e-a21", .input, "Waiting one")]
        #expect(Self.rows(lanes).map(\.info.title) == ["Working one", "Waiting one"])
        #expect(Self.rows(lanes, showsIdle: true).map(\.info.title) == ["Working one", "Waiting one"])
        // Only the waiting subagent asks for the person.
        #expect(SidebarTransientItem.chiefStatus(lanes: lanes).badge == 1)
        #expect(SidebarTransientItem.chiefStatus(lanes: Array(lanes.prefix(3))).badge == nil)
        let menu = SidebarTransientItem.chiefSubagents(lanes: lanes, showsIdle: true, showsDead: true)
        #expect(menu.count == 5)
        #expect(menu.first?.info.activity == .error)
    }

    /// acpmux appends `-<m>` to a name already taken (optchat-chief's `is_turn_name`).
    @Test func dedupedSessionNamesKeepTheirRoleAndNumber() {
        #expect(Self.status([Self.lane("optchat-6b68ac4a-191-2", .input)]) == .waiting)
        let rows = Self.rows([Self.lane("optchat-sub-6b68ac4a-a10", .working, title: "Tenth"),
                              Self.lane("optchat-sub-6b68ac4a-a3-2", .working, title: "Third")])
        // Ordered by subagent number; the rows show task titles, never the a3 / a10 ids.
        #expect(rows.map(\.info.title) == ["Third", "Tenth"])
    }

    @Test func theChiefItemCarriesItsStatusAndIsOffByDefault() {
        let layout = SidebarLayoutDocument(sections: [LayoutSection(id: LayoutSectionID("sec_top"), region: .top, items: [Self.chiefItem])])
        let shown = ChiefSidebar.shared.status
        defer { ChiefSidebar.shared.status = shown }
        ChiefSidebar.shared.status = ChiefSidebar.Status(activity: .waiting, badge: 2)
        let info = SidebarBridge.itemInfo(for: layout, registered: { _ in true })[Self.chiefItem.id]
        #expect(info?.activity == .waiting)
        #expect(info?.badge == nil, "the Chief row counts no badge (cmux#65795)")
        #expect(info?.title == SidebarBuiltIn.chief.title)
        #expect(SidebarBridge.builtInActions[.chief] == "home.openChief")
        #expect(SidebarLayoutDocument.defaults.firstItem(with: .builtIn(.chief)) == nil)
        #expect(ChiefSidebar.menuRemovals(isApp: false, isChief: true) == ["sidebar.item.hideApp", ChiefSidebar.toggleIdleAction],
                "the Chief draws no subagent rows, so it offers no fold for them (cmux#65795)")
        #expect(ChiefSidebar.menuRemovals(isApp: true, isChief: false) == [ChiefSidebar.toggleIdleAction])
    }

    /// The Chief item wears no picture (Lawrence 2026-10-31: "no more default profile pic thing"): it
    /// keeps its plain glyph.
    @Test func theChiefItemWearsNoDefaultPicture() {
        let layout = SidebarLayoutDocument(sections: [LayoutSection(id: LayoutSectionID("sec_top"), region: .top, items: [Self.chiefItem])])
        #expect(SidebarBridge.itemInfo(for: layout, registered: { _ in true })[Self.chiefItem.id]?.favicon == nil)
    }

    /// Leo 2026-10-21: the Chief dragged into a group or a machine list is still the Chief there: the list
    /// draws its status and badge (no band holds it).
    @Test func aChiefListedInAGroupKeepsItsLook() {
        let shown = ChiefSidebar.shared.status
        defer { ChiefSidebar.shared.status = shown }
        ChiefSidebar.shared.status = ChiefSidebar.Status(activity: .waiting, badge: 2)
        let model = SidebarModel()
        let listed = SidebarListItem(id: "itm_chief", ref: .builtIn(.chief), title: SidebarBuiltIn.chief.title)
        let link = SidebarListItem(id: "itm_link", ref: .url("https://cmux.dev"), title: "cmux")
        model.sections = [SidebarSection(kind: .custom(SidebarCustomSection(id: "sec_pinned")), nodes: [.item(listed), .item(link)])]
        #expect(model.listedBuiltIns.map(\.id) == [Self.chiefItem.id])
        let info = SidebarBridge.itemInfo(for: SidebarLayoutDocument(sections: []), registered: { _ in true },
                                          listed: model.listedBuiltIns)[Self.chiefItem.id]
        #expect(info?.activity == .waiting)
        #expect(info?.badge == nil, "the Chief row counts no badge (cmux#65795)")
    }

    /// An unread Chief conversation shows a dot on the item; subagents that need you count no badge on it (cmux#65795).
    @Test func anUnreadChiefConversationShowsADotAndNoBadge() {
        var info = SidebarBuiltIn.chief.defaultInfo
        ChiefSidebar(lanes: AgentLaneStore()).decorate(&info)
        #expect(!info.unreadDot)
        let chief = ChiefSidebar(lanes: AgentLaneStore())
        chief.status = ChiefSidebar.Status(unread: true)
        chief.decorate(&info)
        #expect(info.unreadDot)
        chief.status = ChiefSidebar.Status(activity: .waiting, badge: 1, unread: true)
        chief.decorate(&info)
        #expect(info.unreadDot)
        #expect(info.badge == nil)
    }

    /// cmux#65795: the person asked to revert the subagent rows nested under the Chief and its "2". A working and a
    /// waiting subagent (which the folded list used to draw) add no sidebar row, and the Chief row counts no badge.
    @Test func liveSubagentsDrawNoRowAndNoBadgeOnTheChief() {
        let store = AgentLaneStore()
        for lane in [Self.lane("optchat-sub-6b68ac4a-a1", .working, title: "Fix agent split layouts"),
                     Self.lane("optchat-sub-6b68ac4a-a2", .input, title: "Fix agent split layouts (fork)")] {
            store.lanes[lane.id] = lane
        }
        let chief = ChiefSidebar(lanes: store)
        chief.status = ChiefSidebar.Status(SidebarTransientItem.chiefStatus(lanes: store.lanes.values))
        #expect(chief.allSubagents().count == 2, "the Chief pane's Subagents menu still lists them")
        #expect(!SidebarModel.topItems(chief: chief).contains { SidebarTransientItem.chiefSubagentSession($0.item.id) != nil })
        var info = SidebarBuiltIn.chief.defaultInfo
        chief.decorate(&info)
        #expect(info.badge == nil)
    }

    @Test func foldedHidesIdleSubagentsInNumberOrder() {
        let lanes = [Self.lane("optchat-sub-6b68ac4a-a10", .working, title: "Inspector"),
                     Self.lane("optchat-sub-6b68ac4a-a2", .idle),
                     Self.lane("optchat-sub-6b68ac4a-a3", .failed)]
        let folded = Self.rows(lanes)
        #expect(folded.map(\.info.title) == ["Inspector"], "the idle a2 and the failed a3 fold away")
        #expect(folded.allSatisfy { $0.info.indent == 1 && $0.anchoredOnly })
        let open = Self.rows(lanes, showsIdle: true)
        #expect(open.map(\.info.title) == ["", "Inspector"], "the a2 id never shows")
        #expect(SidebarTransientItem.chiefSubagentSession(open[0].item.id) == "id-optchat-sub-6b68ac4a-a2")
        #expect(SidebarTransientItem.chiefSubagentSession(LayoutItemID("itm_chief")) == nil)
    }

    /// The top row that was Home is the Chief (the person, 2026-11-20: "we replace home with chief"), so the rows
    /// follow it too when the layout has no Chief item.
    @Test func subagentRowsFollowTheChiefItemAndVanishWithoutIt() {
        let rows = Self.rows([Self.lane("optchat-sub-6b68ac4a-a1", .working), Self.lane("optchat-sub-6b68ac4a-a2", .input)])
        let home = LayoutItem(id: LayoutItemID("itm_home"), ref: SidebarLayoutDocument.homeRef)
        let ids = rows.map(\.item.id.rawValue)
        #expect(Self.placed([Self.chiefItem, home], transient: rows) == ["itm_chief"] + ids + ["itm_home"])
        #expect(Self.placed([home, Self.chiefItem], transient: rows) == ["itm_home", "itm_chief"] + ids)
        #expect(Self.placed([home], transient: rows) == ["itm_home"] + ids)
        let store = LayoutItem(id: LayoutItemID("itm_app_store"), ref: .app("cmux/app-store"))
        #expect(Self.placed([store], transient: rows) == ["itm_app_store"], "rows drew with no Chief row to follow")
    }
    /// Home learns which of the Chief's agents started from these lanes (a1019, 2026-11-06: a queued agent that
    /// started with no word in the chat still said Queued). The list names each subagent by its Chief id, and
    /// changes when a subagent's session comes or goes, never on a step of its output.
    @Test func theChiefsLanesNameItsStartedAgentsAndChangeOnlyWhenOneComesOrGoes() {
        let store = AgentLaneStore()
        #expect(store.chiefSubagentPeers.isEmpty)
        store.lanes = ["s1": Self.lane("optchat-sub-6b68ac4a-a1017", .working),
                       "s2": Self.lane("optchat-6b68ac4a-190", .working),
                       "s3": Self.lane("optchat-sub-6b68ac4a-a3-2", .idle),
                       "s4": Self.lane("optchat-compact-6b68ac4a-1", .working)]
        #expect(store.chiefSubagentPeers == ["a1017", "a3"])
        let names = store.names
        store.set("s1", Self.lane("optchat-sub-6b68ac4a-a1017", .input))
        #expect(store.names == names)
        store.set("s5", Self.lane("optchat-sub-6b68ac4a-a1020", .working))
        #expect(store.chiefSubagentPeers == ["a1017", "a3", "a1020"])
        store.set("s1", nil)
        #expect(store.chiefSubagentPeers == ["a3", "a1020"])
    }

    /// Home's agent pills count from each agent's session start (user 2026-11-20), which the Chief's lanes carry
    /// (`createdAt`, acpmux's `createdMs`). An agent with a newer session (a deduped `-2` name) counts from that
    /// one; a step of its output leaves the starts as they were.
    @Test func theChiefsLanesSayWhenEachStartedAgentsSessionBegan() {
        let store = AgentLaneStore()
        let at = { (seconds: Double) in Date(timeIntervalSince1970: 50_000 + seconds) }
        func lane(_ name: String, _ state: AgentActivityLane.State, created: Date?) -> AgentActivityLane {
            AgentActivityLane(id: "id-" + name, name: name, title: name, peer: nil, parent: "optchat-chief:6b68ac4a",
                              state: state, since: nil, error: nil, harness: "claude", createdAt: created)
        }
        store.lanes = ["s1": lane("optchat-sub-6b68ac4a-a1017", .working, created: at(10)),
                       "s2": lane("optchat-6b68ac4a-190", .working, created: at(1)),
                       "s3": lane("optchat-sub-6b68ac4a-a3", .idle, created: at(20)),
                       "s4": lane("optchat-sub-6b68ac4a-a3-2", .working, created: at(90)),
                       "s5": lane("optchat-sub-6b68ac4a-a9", .working, created: nil)]
        #expect(store.chiefSubagentStarts == ["a1017": at(10), "a3": at(90)])
        let starts = store.sessionStarts
        store.set("s1", lane("optchat-sub-6b68ac4a-a1017", .input, created: at(10)))
        #expect(store.sessionStarts == starts)
        // A start that arrives after its session's first lane is taken.
        store.set("s5", lane("optchat-sub-6b68ac4a-a9", .working, created: at(120)))
        #expect(store.chiefSubagentStarts == ["a1017": at(10), "a3": at(90), "a9": at(120)])
    }
}
