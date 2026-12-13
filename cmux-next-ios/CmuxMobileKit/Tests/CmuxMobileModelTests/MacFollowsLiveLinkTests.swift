import Foundation
import Testing
@testable import CmuxMobileModel

/// A Mac this phone holds a live link to is listed online, whatever presence last said without a
/// reason (the rig, 2026-12-11: "Your Macs are offline" over a Mac whose link served the list for
/// the whole of a 13 to 16 s signaling reset).
@MainActor @Suite struct MacFollowsLiveLinkTests {
    static let blipped = MacDevice(id: "a", name: "Studio", isOnline: false, lastSeenAt: Date(timeIntervalSince1970: 1_800_000_000))

    @Test func aMacPresenceCallsOfflineIsOnlineWhileItsLinkIsUp() {
        let shown = Self.blipped.following(link: .connected)
        #expect(shown.isOnline)
        // Nothing else of it changes: the same Mac, the same last-seen time.
        #expect(shown.id == "a" && shown.name == "Studio" && shown.lastSeenAt == Self.blipped.lastSeenAt)
    }

    @Test func withoutALiveLinkPresenceStands() {
        #expect(!Self.blipped.following(link: nil).isOnline)
        #expect(!Self.blipped.following(link: .connecting).isOnline)
        #expect(!Self.blipped.following(link: .failed("Offline")).isOnline)
    }

    /// A Mac that said why it went keeps its word (its link is about to close), and an online Mac
    /// is untouched.
    @Test func aMacThatSaidWhyItWentStaysOffline() {
        var asleep = Self.blipped
        asleep.offlineReason = .sleep
        #expect(asleep.following(link: .connected) == asleep)
        let online = MacDevice(id: "b", name: "Laptop", isOnline: true)
        #expect(online.following(link: .connected) == online)
        #expect(online.following(link: nil) == online)
    }

    /// The list the screens read (Workspaces, Chief Home): the linked Mac is online in it, and it
    /// goes back to presence when the link goes.
    @Test func theRosterListsTheLinkedMacOnline() {
        let memo = MacFilterMemo()
        let team = Team(id: "t", name: "Personal", macs: [Self.blipped, MacDevice(id: "b", name: "Laptop", isOnline: false)])
        #expect(memo.roster(team).visible.map(\.isOnline) == [false, false])
        let linked = memo.roster(team, connection: ["a": .connected, "b": .connecting]).visible
        #expect(linked.first { $0.id == "a" }?.isOnline == true)
        #expect(linked.first { $0.id == "b" }?.isOnline == false)
        #expect(memo.roster(team, connection: ["a": .failed("Offline")]).visible.allSatisfy { !$0.isOnline })
    }
}
