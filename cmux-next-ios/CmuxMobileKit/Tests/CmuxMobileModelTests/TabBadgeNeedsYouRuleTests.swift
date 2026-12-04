import Foundation
import Testing
@testable import CmuxMobileModel

/// Redundant-UI audit workspaces-03 (I40): the Workspaces tab badge counted every workspace with
/// `needsAttention` on any of the team's Macs, while the list's Needs You (`WorkspaceInbox.needsYou`)
/// lists only an online Mac's rows whose list is live. An offline Mac's rows, or rows restored from
/// the cache before the Mac answered, put a number on the tab over a list with no Needs You. The
/// badge now counts by the list's rule: an online Mac of this account, with a live list.
@MainActor
@Suite struct TabBadgeNeedsYouRuleTests {
    static func row(_ id: String, mac: String, attention: Bool = true) -> Workspace {
        Workspace(id: id, macID: mac, title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0),
                  needsAttention: attention)
    }

    static func team(online: Set<String>) -> Team {
        Team(id: "t", name: "T", macs: ["m1", "m2"].map { MacDevice(id: $0, name: $0, isOnline: online.contains($0)) })
    }

    static func store(online: Set<String>, rows: [Workspace]) -> AppStore {
        AppStore(teams: [team(online: online)], activeTeamID: "t", workspaces: rows, feed: [], tabMemory: .inMemory())
    }

    /// The offline Mac's waiting row is folded under its line, not in Needs You: no badge for it.
    @Test func anOfflineMacsRowsAreNotCounted() {
        let store = Self.store(online: ["m1"], rows: [Self.row("a", mac: "m1"), Self.row("b", mac: "m2"), Self.row("c", mac: "m2")])
        #expect(store.attentionCount == 1)
        // The Mac comes online: its rows are listed, so counted.
        store.teams = [Self.team(online: ["m1", "m2"])]
        #expect(store.attentionCount == 3)
        // Both go offline: nothing in Needs You, nothing on the tab.
        store.teams = [Self.team(online: [])]
        #expect(store.attentionCount == 0)
    }

    /// Rows restored from the cache show as idle until their Mac answers (never "is waiting" from a
    /// cache): the badge waits for the Mac's own list too, and drops when the list goes stale again.
    @Test func cachedRowsAreCountedOnlyOnceTheMacsListIsLive() {
        let store = Self.store(online: ["m1"], rows: [Self.row("a", mac: "m1"), Self.row("b", mac: "m1")])
        store.tracksMacData = true
        #expect(store.attentionCount == 0, "no data for the Mac yet")
        store.handleMacData(.restored(count: 2, savedAt: Date(timeIntervalSince1970: 1)), macID: "m1")
        store.handleMacData(.connecting, macID: "m1")
        #expect(store.macDataPhase("m1") == .cached(.connecting))
        #expect(store.attentionCount == 0, "last-known rows")
        store.handleMacData(.received(count: 2), macID: "m1")
        #expect(store.attentionCount == 2, "the Mac's live list")
        store.handleMacData(.disconnected(at: Date()), macID: "m1")
        #expect(store.attentionCount == 0, "the link dropped: the rows are last known again")
    }

    /// A teammate's Mac is not listed in Workspaces (workspaces-09): its rows never count.
    @Test func aTeammatesMacsRowsAreNotCounted() {
        let store = Self.store(online: ["m1", "m2"], rows: [Self.row("a", mac: "m1"), Self.row("b", mac: "m2")])
        #expect(store.attentionCount == 2)
        store.teammateMacIDs = ["m2"]
        #expect(store.attentionCount == 1)
        store.teammateMacIDs = []
        #expect(store.attentionCount == 2)
    }

    /// The incremental paths (a tree update, one Mac's rows) keep the same rule.
    @Test func rowUpdatesOnAnUncountedMacLeaveTheBadge() {
        let store = Self.store(online: ["m1"], rows: [Self.row("a", mac: "m1", attention: false), Self.row("b", mac: "m2", attention: false)])
        #expect(store.attentionCount == 0)
        store.workspaces = [Self.row("a", mac: "m1", attention: false), Self.row("b", mac: "m2")]
        #expect(store.attentionCount == 0, "the offline Mac's row")
        store.updateWorkspaces(macID: "m2", rows: [Self.row("b", mac: "m2")])
        #expect(store.attentionCount == 0)
        store.updateWorkspaces(macID: "m1", rows: [Self.row("a", mac: "m1")])
        #expect(store.attentionCount == 1)
        store.workspaces = [Self.row("a", mac: "m1", attention: false), Self.row("b", mac: "m2")]
        #expect(store.attentionCount == 0)
    }
}

/// The Workspaces list leaves a teammate's Macs out of its roster (workspaces-09), memoized on
/// the set left out as on the team's Macs.
@MainActor
@Suite struct MacRosterLeavingOutTests {
    @Test func rosterLeavesOutTheNamedMacs() {
        let team = Team(id: "t", name: "T", macs: [
            MacDevice(id: "mine", name: "Studio", isOnline: true, ownerUserID: "me"),
            MacDevice(id: "theirs", name: "Lawrence's Mac", isOnline: true, ownerUserID: "them"),
        ])
        let memo = MacFilterMemo()
        #expect(memo.roster(team).visible.map(\.id) == ["mine", "theirs"])
        #expect(memo.roster(team, leavingOut: ["theirs"]).visible.map(\.id) == ["mine"])
        #expect(memo.roster(team, leavingOut: []).visible.map(\.id) == ["mine", "theirs"], "the set left out is part of the memo's key")
    }
}
