import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// The Chief tab's badge (``ChiefSession/tabBadge``, ``ChiefSources/tabBadge``), drawn as the
/// Workspaces tab's count is: a reply from Chief that arrives while the conversation is off screen
/// counts, opening the conversation reads it, and a relaunch does not count it again, because the
/// read position is kept where the conversation keeps it (the Mac's read cursor, or this phone's
/// own with Send Read Receipts off).
@Suite(.serialized) @MainActor struct ChiefTabBadgeTests {
    private func preferences() -> ChiefPreferences {
        let name = "chief-tab-badge-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return ChiefPreferences(defaults: defaults)
    }

    /// The Mac: its conversation owner (`daemon`), and Chief's engine for the session's engine read.
    private func newMac() -> ScriptedChiefMac { ScriptedChiefMac([(true, ScriptedChiefMac.report)]) }

    /// A launch of the app against the Mac's Chief: a new session over a new link, with what this
    /// phone kept (`preferences`).
    private func launch(_ mac: ScriptedChiefMac, _ preferences: ChiefPreferences) async throws -> ChiefSession {
        let link = MockMacLink { _, request in mac.respond(request) }
        let client = DaemonClient(channel: try await link.openChannel(service: ChiefDaemonBackend.service, args: [:]))
        let session = ChiefSession(backend: ChiefOfflineBackend(), preferences: preferences, clock: ImmediateClock(),
                                   notifications: NotificationCenter())
        session.use(ChiefDaemonBackend(client: client, preferences: preferences))
        try await waitUntil("Chief's conversation") { session.conversationID == "conv_chief" && session.store.hasLoadedNewest }
        return session
    }

    /// Chief posts on its own (a turn that finished): the event rides the next reply on the link.
    private func chiefPosts(_ text: String, _ daemon: FakeDaemon, _ session: ChiefSession) async {
        daemon.queueChiefMessage(text)
        await session.backend.setTyping(false)
    }

    @Test(arguments: [true, false])
    func aReplyOffScreenCountsUntilViewedAndARelaunchDoesNotCountItAgain(receipts: Bool) async throws {
        let mac = newMac()
        let daemon = mac.daemon
        let preferences = preferences()
        if !receipts { preferences.setSendsReadReceipts(false, "conv_chief") }
        let session = try await launch(mac, preferences)
        let sources = ChiefSources(mac: session, cloud: ChiefSession(backend: ChiefOfflineBackend(), preferences: preferences),
                                   selection: UserDefaults(suiteName: "chief-tab-badge-sources-\(UUID().uuidString)")!)
        #expect(session.tabBadge == 0, "nothing from Chief yet")

        // Arrives with the person on another tab: unread, one per message, as Workspaces counts.
        await chiefPosts("Done: the tests pass.", daemon, session)
        try await waitUntil("the first reply counts") { session.tabBadge == 1 }
        await chiefPosts("Opened a pull request.", daemon, session)
        try await waitUntil("the second reply counts") { session.tabBadge == 2 }
        #expect(sources.tabBadge == 2, "the tab shows the main Chief's count")

        // Viewed: the Chief tab shows the conversation (its screen marks it on screen and viewing).
        session.isVisible = true
        session.markSeen()
        session.store.setViewing(true)
        try await waitUntil("viewing reads them") { session.tabBadge == 0 }
        #expect(sources.tabBadge == 0)
        session.store.setViewing(false)
        session.isVisible = false
        #expect(session.tabBadge == 0, "leaving the conversation does not bring them back")
        // The read goes to the Mac on its own task; with receipts off it stays on the phone.
        let toldTheMac = { daemon.ops.contains { $0["kind"] as? String == "read_cursor.set" && $0["seq"] as? Int == 2 } }
        if receipts {
            try await waitUntil("the Mac's read cursor moves") { toldTheMac() }
        } else {
            try await waitUntil("the phone keeps the read position") { preferences.readHere("conv_chief") == 2 }
        }
        session.store.stop()

        // Relaunch: the read position comes back with the conversation, so nothing is unread again.
        let relaunched = try await launch(mac, preferences)
        try await waitUntil("the kept read position") { relaunched.store.lastReadSeq == 2 }
        #expect(relaunched.tabBadge == 0, "a relaunch counts what was read again")
        // Only what comes after counts.
        await chiefPosts("One more thing.", daemon, relaunched)
        try await waitUntil("a new reply after the relaunch counts") { relaunched.tabBadge == 1 }
        if !receipts { #expect(!toldTheMac(), "with receipts off the read position stays on the phone") }
        relaunched.store.stop()
    }

    /// Hide Alerts: the Mac's Chief item shows no dot for a muted conversation, so the tab shows no count.
    @Test func aMutedChiefShowsNoBadge() async throws {
        let mac = newMac()
        let daemon = mac.daemon
        let preferences = preferences()
        preferences.setMuted(true, "conv_chief")
        let session = try await launch(mac, preferences)
        await chiefPosts("Done: the tests pass.", daemon, session)
        try await waitUntil("the reply is unread") { session.unreadCount == 1 }
        #expect(session.isMuted)
        #expect(session.tabBadge == 0, "a muted Chief counts on the tab")
        session.setMuted(false)
        try await waitUntil("unmuted, it counts") { session.tabBadge == 1 }
        session.store.stop()
    }
}
