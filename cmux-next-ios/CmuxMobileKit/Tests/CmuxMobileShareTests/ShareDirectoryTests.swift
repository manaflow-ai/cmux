import Foundation
import Testing
@testable import CmuxMobileShare

/// The destination picker: Chief first, then Recents, agents and terminals by their latest
/// activity; search across title, workspace and Mac.
@Suite struct ShareDirectoryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var destinations: [ShareDestination] {
        [
            .chief(macID: "m1", macName: "Studio"),
            ShareDestination(id: "agent:m1:w1:a", kind: .agent, title: "Fix login flow", workspaceTitle: "web",
                             macID: "m1", macName: "Studio", workspaceID: "w1", tabID: "a", harness: "claude",
                             activityAt: now.addingTimeInterval(-600)),
            ShareDestination(id: "agent:m1:w2:b", kind: .agent, title: "Release notes", workspaceTitle: "docs",
                             macID: "m1", macName: "Studio", workspaceID: "w2", tabID: "b", harness: "codex",
                             activityAt: now.addingTimeInterval(-60)),
            ShareDestination(id: "terminal:m2:w3:c", kind: .terminal, title: "zsh", workspaceTitle: "Café",
                             macID: "m2", macName: "MacBook Air", workspaceID: "w3", tabID: "c"),
        ]
    }

    @Test func sectionsComeInOrderByActivity() {
        let directory = ShareDirectory(destinations: destinations, recents: ShareRecents(), query: "")
        #expect(directory.sections.map(\.section) == [.chief, .agents, .terminals])
        #expect(directory.sections[1].destinations.map(\.title) == ["Release notes", "Fix login flow"])
    }

    /// Chief leads even when another destination was used last, and is never repeated in Recents
    /// (Aziz, 2026-12-21: Chief is the first and default destination).
    @Test func chiefLeadsAndIsNeverARecent() {
        var recents = ShareRecents()
        recents.record(ShareDestination.chiefID, at: now.addingTimeInterval(-20))
        recents.record("agent:m1:w1:a", at: now)
        let directory = ShareDirectory(destinations: destinations, recents: recents, query: "")
        #expect(directory.sections.map(\.section) == [.chief, .recents, .agents, .terminals])
        #expect(directory.sections[1].destinations.map(\.id) == ["agent:m1:w1:a"])
        #expect(directory.all.first?.id == ShareDestination.chiefID)
        #expect(directory.all.count == destinations.count, "each destination shows once")
    }

    /// A recent destination shows in Recents alone, not again in its own section.
    @Test func recentsComeAfterChiefOnce() {
        var recents = ShareRecents()
        recents.record("terminal:m2:w3:c", at: now.addingTimeInterval(-10))
        recents.record("agent:m1:w1:a", at: now)
        recents.record("gone:tab", at: now)
        let directory = ShareDirectory(destinations: destinations, recents: recents, query: "")
        #expect(directory.sections.map(\.section).prefix(2) == [.chief, .recents])
        #expect(directory.sections[1].destinations.map(\.id) == ["agent:m1:w1:a", "terminal:m2:w3:c"],
                "a destination that no longer exists is skipped")
        #expect(directory.all.count == destinations.count, "each destination shows once")
        #expect(!directory.sections.map(\.section).contains(.terminals))
    }

    @Test func recentsKeepTheLatestFour() {
        var recents = ShareRecents()
        for index in 0..<6 { recents.record("d\(index)") }
        recents.record("d3")
        #expect(recents.ids == ["d3", "d5", "d4", "d2"])
    }

    /// Search matches every word against title, workspace, Mac and agent, ignoring case and accents;
    /// Recents is not shown while searching.
    @Test func searchMatchesTitleWorkspaceAndMac() {
        var recents = ShareRecents()
        recents.record("agent:m1:w1:a")
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "cafe").all.map(\.id) == ["terminal:m2:w3:c"])
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "studio LOGIN").all.map(\.id) == ["agent:m1:w1:a"])
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "codex").all.map(\.id) == ["agent:m1:w2:b"])
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "air").all.map(\.title) == ["zsh"])
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "nothing like it").isEmpty)
        #expect(ShareDirectory(destinations: destinations, recents: recents, query: "a").sections.map(\.section).contains(.recents) == false)
    }

    /// The Workspaces list: one row per workspace in the snapshot's (activity) order, opening to its
    /// chats then terminals; Chief is not a workspace.
    @Test func workspacesGroupChatsAndTerminals() {
        let extra = ShareDestination(id: "terminal:m1:w1:t", kind: .terminal, title: "claude", workspaceTitle: "web",
                                     macID: "m1", macName: "Studio", workspaceID: "w1", tabID: "t",
                                     workspaceIcon: "globe", workspacePlace: "main")
        let workspaces = ShareDirectory.workspaces(destinations + [extra])
        #expect(workspaces.map(\.title) == ["web", "docs", "Café"])
        #expect(workspaces[0].agents.map(\.id) == ["agent:m1:w1:a"])
        #expect(workspaces[0].terminals.map(\.id) == ["terminal:m1:w1:t"])
        #expect(workspaces[0].all.map(\.id) == ["agent:m1:w1:a", "terminal:m1:w1:t"])
        #expect(workspaces[2].detail == "MacBook Air")
        let placed = ShareWorkspace(id: "x", title: "web", icon: nil, place: "main", macID: nil, macName: "Studio",
                                    activityAt: nil, agents: [], terminals: [])
        #expect(placed.detail == "main · Studio")
    }

    @Test func detailNamesWorkspaceAndMac() {
        #expect(destinations[1].detail == "web · Studio")
        #expect(ShareDestination.chief().detail == "")
    }
}

@Suite struct ShareSnapshotTests {
    @Test func roundTripsAndSkipsAnUnchangedWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-snapshot-\(UUID().uuidString)")
        let store = ShareSnapshotStore(directory: dir)
        #expect(store.read() == nil)
        let snapshot = ShareSnapshot(account: .ready, userID: "u", macs: [.init(id: "m1", name: "Studio", isOnline: true)],
                                     destinations: [.chief(macID: "m1", macName: "Studio")],
                                     writtenAt: Date(timeIntervalSince1970: 100))
        #expect(try store.write(snapshot))
        #expect(store.read() == snapshot)
        var later = snapshot
        later.writtenAt = Date(timeIntervalSince1970: 200)
        #expect(try store.write(later) == false, "only the time changed: nothing written")
        later.macs[0].isOnline = false
        #expect(try store.write(later))
        #expect(store.read()?.allMacsOffline == true)
    }

    @Test func onlineFollowsTheDestinationsMac() {
        let snapshot = ShareSnapshot(account: .ready, userID: "u", macs: [.init(id: "m1", name: "A", isOnline: false),
                                                                       .init(id: "m2", name: "B", isOnline: true)],
                                     destinations: [])
        #expect(!snapshot.isOnline(ShareDestination(id: "x", kind: .terminal, title: "t", macID: "m1")))
        #expect(snapshot.isOnline(ShareDestination(id: "y", kind: .agent, title: "t", macID: "m2")))
        #expect(!snapshot.isOnline(ShareDestination(id: "z", kind: .agent, title: "t", macID: "gone")))
        #expect(snapshot.isOnline(.chief()), "Cloud Chief has no Mac")
        #expect(!snapshot.allMacsOffline)
    }
}

@Suite struct ShareURLTests {
    /// The scheme is the app's own bundle id: a tagged dev build's share never opens NIGHTLY.
    @Test func linksCarryTheJobForThisBuildOnly() throws {
        let id = UUID()
        let url = try #require(ShareURL.make(scheme: "dev.cmux.mobile.ios-share-extension", job: id))
        #expect(url.absoluteString == "dev.cmux.mobile.ios-share-extension://share?job=\(id.uuidString)")
        #expect(ShareURL.job(in: url, scheme: "dev.cmux.mobile.ios-share-extension") == id)
        #expect(ShareURL.job(in: url, scheme: "com.cmux.app") == nil)
        #expect(ShareURL.job(in: try #require(URL(string: "com.cmux.app://share?job=nope")), scheme: "com.cmux.app") == nil)
        #expect(ShareURL.job(in: try #require(URL(string: "com.cmux.app://tab?job=\(id)")), scheme: "com.cmux.app") == nil)
    }

    @Test func theAppIDComesFromTheExtensions() {
        #expect(ShareURL.appBundleID(fromExtension: "com.cmux.app.share") == "com.cmux.app")
        #expect(ShareURL.appBundleID(fromExtension: "dev.cmux.mobile.tag.share") == "dev.cmux.mobile.tag")
    }

    @Test func emptyJobsAreEmpty() {
        #expect(ShareJob(userID: nil, destination: .chief(), text: "  \n", items: []).isEmpty)
        #expect(!ShareJob(userID: nil, destination: .chief(), text: "hi", items: []).isEmpty)
    }
}
