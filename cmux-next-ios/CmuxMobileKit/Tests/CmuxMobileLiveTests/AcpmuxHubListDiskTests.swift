import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The chat list's copy on disk (Aziz, 2026-12-11: the chat list is read once per connection,
/// "since" after a reconnect, with a disk copy across relaunches). #81192 made a reconnect follow
/// the list, but the position and the rows lived in the hub's memory: every launch of the app
/// read the Mac's whole list again (9 replies of about 1 MB on his Mac). A hub that keeps its
/// list on disk follows it after a relaunch too.
///
/// The Mac here is ``AcpmuxHubListFollowTests/MacModel``: it outlives the hubs, as a Mac
/// outlives the phone app's runs.
@MainActor
@Suite(.serialized) struct AcpmuxHubListDiskTests {
    typealias Mac = AcpmuxHubListFollowTests.MacModel

    static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "chat-list-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// One run of the app: a new hub (and a new store object) over the same folder.
    static func launch(_ directory: URL, account: String = "acct-a", mac: String = "mac-1") -> (hub: AcpmuxHub, disk: AcpmuxListDisk) {
        let disk = AcpmuxListDisk(directory: directory)
        let hub = AcpmuxHub()
        hub.keepList(in: disk, account: account, mac: mac)
        return (hub, disk)
    }

    static func linkUp(_ hub: AcpmuxHub, _ mac: Mac) async { await AcpmuxHubListFollowTests.linkUp(hub, mac) }

    /// 366 chats. The first run reads the list. The app is killed; meanwhile a chat is renamed,
    /// one starts and one is purged. The next run reads none of the list's pages: its watch
    /// follows from the position the first run kept, and the list it holds is the Mac's, without
    /// the purged chat. Before the fix the second run read every page again.
    @Test func aRelaunchFollowsTheListFromItsDiskCopy() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 366)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        #expect(AcpmuxHubListFollowTests.held(first.hub) == mac.titles)
        let pages = mac.count("_acpmux/sessions", on: 1)
        #expect(pages > 0)
        first.disk.flush()

        mac.change("s200", title: "Renamed while the app was closed")
        mac.change("new-1", title: "Started while the app was closed")
        mac.purge("s300")

        let second = Self.launch(folder)
        await Self.linkUp(second.hub, mac)
        #expect(second.hub.isReady)
        #expect(mac.count("_acpmux/sessions", on: 2) == 0, "a relaunch read the list's pages again")
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 2).first)?.after == 0,
                "a relaunch's watch named no position to follow from")
        #expect(AcpmuxHubListFollowTests.held(second.hub) == mac.titles, "the list after a relaunch is not the Mac's")
        #expect(second.hub.sessions["s300"] == nil, "a chat purged while the app was closed is still listed")
        #expect(second.hub.sessions["new-1"]?.title == "Started while the app was closed")
        let relaunch = mac.bytes("_acpmux/watch", on: 2) + mac.bytes("_acpmux/sessions", on: 2)
        print("CHAT-LIST-DISK relaunch: \(mac.count("_acpmux/sessions", on: 2)) _acpmux/sessions requests, \(relaunch) B of list replies "
            + "(first run: \(pages) requests, \(mac.bytes("_acpmux/sessions", on: 1) + mac.bytes("_acpmux/watch", on: 1)) B)")
        #expect(relaunch < 64 * 1024, "a relaunch's list replies were \(relaunch) B")

        // And the run after that follows from where the second one ended.
        second.disk.flush()
        mac.change("s7", title: "Renamed again")
        let third = Self.launch(folder)
        await Self.linkUp(third.hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 3) == 0)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 3).first)?.after == 3)
        #expect(AcpmuxHubListFollowTests.held(third.hub) == mac.titles)
    }

    /// What a Chats list opened after a relaunch starts from (verifier, 2026-12-13, V7.2: the page
    /// showed rows from an earlier run for as long as its own read took, 18 s on a frozen service,
    /// after the hub's follow had already said one chat was deleted, one renamed and one added).
    /// The hub's list is the one the page starts from: nothing before the Mac answers, and once
    /// the follow is in, the Mac's newest chats as they are now, with no list page read for it.
    @Test func aChatsListStartsFromWhatTheHubLearned() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 366)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()

        mac.change("s2", title: "Renamed while the app was closed")
        mac.change("new-1", title: "Started while the app was closed")
        mac.purge("s1")

        let second = Self.launch(folder)
        #expect(second.hub.heldChats(limit: 100) == nil, "rows were offered before the Mac answered")
        await Self.linkUp(second.hub, mac)
        let held = try #require(second.hub.heldChats(limit: 100), "the hub followed its list and offers none of it")
        #expect(held.rows.count == 100)
        #expect(Array(held.rows.prefix(5).map(\.id)) == ["new-1", "s2", "s0", "s3", "s4"], "not the Mac's newest chats, newest first")
        #expect(held.rows.first { $0.id == "s2" }?.title == "Renamed while the app was closed")
        #expect(!held.rows.contains { $0.id == "s1" }, "a chat deleted while the app was closed is offered")
        #expect(mac.count("_acpmux/sessions", on: 2) == 0)

        // A list read under way (the Mac could not follow): the hub's rows are not yet the Mac's.
        mac.restart()
        mac.hangPages = true
        await second.hub.bind(nil)
        await second.hub.bind(mac.channel())
        #expect(second.hub.isReady)
        #expect(second.hub.heldChats(limit: 100) == nil, "rows of a list still being read were offered as current")
        await second.hub.bind(nil)
    }

    /// The hub's row says whether a chat list shows the chat, as a list page's row does: not a
    /// peer's, a side chat's, a subagent's, or one with no agent.
    @Test func aRowSaysWhetherAChatListShowsIt() throws {
        func row(_ extra: String) throws -> AcpmuxSession {
            let data = Data(#"{"sessionId":"x","harness":"claude","cwd":"/x","status":"idle"\#(extra)}"#.utf8)
            return try #require(AcpmuxSession(try JSONDecoder().decode(JSONValue.self, from: data)))
        }
        #expect(try row("").listed)
        #expect(try row(#","tags":{"archived":"1"},"startedBy":null"#).listed)
        #expect(try !row(#","peer":"other-mac""#).listed)
        #expect(try !row(#","tags":{"side":"y"}"#).listed)
        #expect(try !row(#","spawnedBy":"y""#).listed)
        #expect(try !row(#","startedBy":"y""#).listed)
        let none = try #require(AcpmuxSession(try JSONDecoder().decode(JSONValue.self, from: Data(#"{"sessionId":"x","cwd":"/x"}"#.utf8))))
        #expect(!none.listed)
    }

    /// The hub shows no row of the copy before the Mac answers: a row from disk may be of a chat
    /// that is gone, hidden from phones since, or no longer waiting on the person. The rows come
    /// in with the follow that makes them current, in one step.
    @Test func noRowOfTheCopyShowsBeforeTheMacAnswers() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 40)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1")?.rows.count == 40, "the list read to its end was not kept")

        let second = Self.launch(folder)
        await second.hub.bind(nil)
        #expect(second.hub.sessions.isEmpty)
        #expect(!second.hub.isReady)
    }

    /// The copy is one account's list of one Mac: another account, or another Mac of the same
    /// account, starts with nothing and reads its list.
    @Test func anotherAccountOrMacNeverStartsFromTheCopy() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 150)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()

        let other = Self.launch(folder, account: "acct-b")
        await Self.linkUp(other.hub, mac)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 2).first) == nil, "another account followed the first one's list")
        #expect(mac.count("_acpmux/sessions", on: 2) > 0)

        let otherMac = Self.launch(folder, mac: "mac-2")
        await Self.linkUp(otherMac.hub, mac)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 3).first) == nil, "another Mac's hub followed this Mac's list")

        // A file put under another account's name is not that account's: what it says inside decides.
        var entry = try #require(first.disk.load(account: "acct-a", mac: "mac-1"))
        entry.account = "acct-a"
        let stolen = AcpmuxListDisk.file(in: folder, account: "acct-c", mac: "mac-1")
        try JSONEncoder().encode(entry).write(to: stolen)
        #expect(AcpmuxListDisk(directory: folder).load(account: "acct-c", mac: "mac-1") == nil)
    }

    /// The Mac's acpmux restarted while the app was closed: the position kept is of another run,
    /// so the Mac answers its list and the phone reads it, once. A chat purged meanwhile is gone
    /// after that read, and the copy kept then is followed by the next launch.
    @Test func aMacThatCannotFollowTheCopyIsReadOnce() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 150)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()

        mac.purge("s120")
        mac.change("s3", title: "Renamed before the restart")
        mac.restart()

        let second = Self.launch(folder)
        await Self.linkUp(second.hub, mac)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 2).first) != nil)
        #expect(mac.count("_acpmux/sessions", on: 2) > 0, "the list of a Mac that could not follow was not read")
        #expect(AcpmuxHubListFollowTests.held(second.hub) == mac.titles)
        #expect(second.hub.sessions["s120"] == nil, "a chat purged while the app was closed is still listed")
        second.disk.flush()

        let third = Self.launch(folder)
        await Self.linkUp(third.hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 3) == 0, "the list read after the restart was not kept")
        #expect(AcpmuxHubListFollowTests.held(third.hub) == mac.titles)
    }

    /// A list read that began and never ended (the app was killed in it) leaves no copy: the
    /// rows on disk were of the list before, and the Mac's phone host now vouches for the new
    /// one. The next launch reads the list.
    @Test func aListReadThatBeganLeavesNoCopyBehind() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 150)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1") != nil)

        // The Mac cannot follow, and its later pages never come: the read is under way when the app dies.
        mac.restart()
        mac.hangPages = true
        await first.hub.bind(nil)
        await first.hub.bind(mac.channel())
        first.disk.flush()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1") == nil, "the copy of the list before outlived the start of a new list read")
        await first.hub.bind(nil)
        mac.hangPages = false

        let second = Self.launch(folder)
        await Self.linkUp(second.hub, mac)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 3).first) == nil)
        #expect(AcpmuxHubListFollowTests.held(second.hub) == mac.titles)
    }

    /// Sign-out: every copy goes, and a hub told to stop keeping its list writes none after.
    @Test func signOutRemovesEveryCopyAndNothingIsWrittenAfter() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 60)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1") != nil)

        first.hub.stopKeepingList()
        first.disk.removeAll()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1") == nil)
        mac.change("s1", title: "Changed after sign-out")
        await Self.linkUp(first.hub, mac)
        first.hub.saveList()
        first.disk.flush()
        #expect(first.disk.load(account: "acct-a", mac: "mac-1") == nil, "a list was written after sign-out")
    }

    /// A copy of another format, or one that does not parse, is no copy.
    @Test func anUnreadableCopyIsIgnored() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 60)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        first.disk.flush()
        var entry = try #require(first.disk.load(account: "acct-a", mac: "mac-1"))
        #expect(entry.rows.count == 60)
        #expect(entry.seq == 0)
        let file = AcpmuxListDisk.file(in: folder, account: "acct-a", mac: "mac-1")

        entry.version = AcpmuxListDisk.formatVersion + 1
        try JSONEncoder().encode(entry).write(to: file)
        #expect(AcpmuxListDisk(directory: folder).load(account: "acct-a", mac: "mac-1") == nil)
        try Data("{not json".utf8).write(to: file)
        #expect(AcpmuxListDisk(directory: folder).load(account: "acct-a", mac: "mac-1") == nil)

        let second = Self.launch(folder)
        await Self.linkUp(second.hub, mac)
        #expect(AcpmuxHubListFollowTests.cursor(mac.params("_acpmux/watch", on: 2).first) == nil)
        #expect(AcpmuxHubListFollowTests.held(second.hub) == mac.titles)
    }

    /// The app goes to the background on a connection that has lived a while: the rows kept are
    /// the ones held now, so the next launch's follow brings only what changed after.
    @Test func theBackgroundSaveKeepsTheRowsHeldNow() async throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac(chats: 60)
        let first = Self.launch(folder)
        await Self.linkUp(first.hub, mac)
        mac.change("s4", title: "Renamed on the live connection")
        _ = try await first.hub.newestChats(timeout: .seconds(20))
        first.hub.saveList()
        first.disk.flush()
        let entry = try #require(first.disk.load(account: "acct-a", mac: "mac-1"))
        #expect(entry.rows.first { $0.id == "s4" }?.title == "Renamed on the live connection")
        #expect(entry.seq == 1)
    }
}
