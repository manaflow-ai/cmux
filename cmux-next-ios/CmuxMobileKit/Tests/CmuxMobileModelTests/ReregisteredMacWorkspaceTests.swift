import Foundation
import Testing
@testable import CmuxMobileModel

/// A Mac that registered again keeps its old registration in the team's Mac list, offline,
/// and the phone's snapshot restores both registrations' rows. They share workspace ids (one
/// machine, one daemon), and the old Mac's list came first, so a workspace page read the old
/// copy: its tabs named the old Mac and Nov 25 surfaces, and no terminal attached (2026-12-02,
/// a phone whose terminals stopped loading once its Mac re-registered on 2026-11-29).
@MainActor
@Suite struct ReregisteredMacWorkspaceTests {
    static let old = "332c755c-old"
    static let live = "630d3aa7-live"

    static func workspace(mac: String, tab: String) -> Workspace {
        Workspace(id: "c6b79c90", macID: mac, title: "34263", directory: "~",
                  tabs: [WorkspaceTab(id: tab, kind: .terminal, title: "zsh")],
                  lastActivityAt: Date(timeIntervalSince1970: 0))
    }

    func store(liveOnline: Bool = true) -> AppStore {
        let macs = [MacDevice(id: Self.old, name: "cmux’s MacBook Pro (3) (NIGHTLY)", isOnline: false),
                    MacDevice(id: Self.live, name: "cmux’s MacBook Pro (3) (NIGHTLY)", isOnline: liveOnline)]
        // The snapshot's order: the old registration's rows before the live one's.
        return AppStore(teams: [Team(id: "t", name: "T", macs: macs)], activeTeamID: "t",
                        workspaces: [Self.workspace(mac: Self.old, tab: "s122924"),
                                     Self.workspace(mac: Self.live, tab: "s186556")],
                        feed: [], tabMemory: .inMemory())
    }

    @Test func theLiveMacsCopyWinsOverTheOldRegistrations() {
        let store = store()
        store.handleMacData(.restored(count: 1, savedAt: Date()), macID: Self.old)
        store.handleMacData(.received(count: 1), macID: Self.live)
        store.macConnection[Self.live] = .connected
        let found = store.workspace(id: "c6b79c90")
        #expect(found?.macID == Self.live)
        #expect(found?.tabs.first?.id == "s186556")
    }

    /// A list still marked live after its link went (no `.connected`) is not the Mac answering
    /// now: presence decides, as for any other Mac.
    @Test func aLiveListWithNoLinkRanksByPresenceOnly() {
        let macs = [MacDevice(id: Self.old, name: "A", isOnline: true), MacDevice(id: Self.live, name: "B", isOnline: false)]
        let store = AppStore(teams: [Team(id: "t", name: "T", macs: macs)], activeTeamID: "t",
                             workspaces: [Self.workspace(mac: Self.live, tab: "s1"), Self.workspace(mac: Self.old, tab: "s2")],
                             feed: [], tabMemory: .inMemory())
        store.handleMacData(.received(count: 1), macID: Self.live)
        #expect(store.workspace(id: "c6b79c90")?.macID == Self.old)
        store.macConnection[Self.live] = .connected
        #expect(store.workspace(id: "c6b79c90")?.macID == Self.live)
    }

    /// Rows another team's Mac still holds during a team switch never win over the active team's.
    @Test func anotherTeamsOnlineMacNeverWins() {
        let store = AppStore(teams: [Team(id: "other", name: "O", macs: [MacDevice(id: "o", name: "O", isOnline: true)]),
                                     Team(id: "t", name: "T", macs: [MacDevice(id: Self.live, name: "B", isOnline: true)])],
                             activeTeamID: "t",
                             workspaces: [Self.workspace(mac: "o", tab: "s1"), Self.workspace(mac: Self.live, tab: "s2")],
                             feed: [], tabMemory: .inMemory())
        store.handleMacData(.received(count: 1), macID: "o")
        store.macConnection["o"] = .connected
        #expect(store.workspace(id: "c6b79c90")?.macID == Self.live)
    }

    @Test func anOnlineMacsCopyWinsBeforeItsListComes() {
        let store = store()
        #expect(store.workspace(id: "c6b79c90")?.macID == Self.live)
    }

    @Test func withNoMacOnlineTheFirstCopyStands() {
        let store = store(liveOnline: false)
        #expect(store.workspace(id: "c6b79c90")?.macID == Self.old)
    }
}
