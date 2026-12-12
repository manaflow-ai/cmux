import CmuxHomeCore
import CmuxNextDaemon
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextTestSupport
import Foundation
import Testing

/// RFD 0226 (Home sidebar, item 6): `HomeSidebarSource.isPinned` answers a menu title or palette state. It built the whole
/// Home model per query (each row's display item, the Chief names); it now caches one pinned-id lookup per pass from the
/// shared pinned rule (`HomeInboxMapping.pinnedIDs`), so each query is O(1) and matches `model().pinned`.
@MainActor
@Suite struct HomeIsPinnedWithoutModelTests {
    private final class RowCalls { var count = 0 }

    private static func inboxReply(_ rows: [(id: String, pinned: Bool)]) throws -> HomeInboxRequest.Response {
        let encoded: [[String: Any]] = rows.map { row in
            [
                "id": row.id,
                "kind": "direct",
                "name": row.id,
                "unread": 0,
                "activity_at": "2026-11-27T00:00:00Z",
                "pinned": row.pinned,
                "marked_unread": false,
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: ["me": HomeUnreadWithoutModelTests.me.id.rawValue, "rows": encoded])
        return try JSONDecoder().decode(HomeInboxRequest.Response.self, from: data)
    }

    @Test func isPinnedAsksForNoDisplayInputBuildsOneLookupPerPassAndMatchesTheGrid() {
        let suite = "cmux.tests.homeIsPinned.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = HomeUnreadWithoutModelTests.Calls()
        let listed = HomeUnreadWithoutModelTests.rows()
        let rowCalls = RowCalls()
        let source = HomeSidebarSource(store: HomePinStore(defaults: defaults), account: { "acct" }, rows: { rowCalls.count += 1; return listed },
                                       me: { HomeUnreadWithoutModelTests.me.id }, contacts: { calls.contacts += 1; return [] },
                                       chiefAvatars: { calls.avatars += 1; return [:] })
        source.reloadPins()
        source.setPinned(true, ConversationID("conv_leo"))
        source.setPinned(true, ConversationID("conv_austin"))
        source.setPinned(false, ConversationID("conv_austin"))

        rowCalls.count = 0
        let ids = listed.map(\.id) + [ConversationID("conv_unknown")]
        let answers = ids.map(source.isPinned)
        #expect(calls.contacts == 0 && calls.avatars == 0, "isPinned built the list's display model")
        #expect(rowCalls.count == 1, "isPinned should build one lookup per pass rather than calling listed() per query")
        let grid = Set(source.model().pinned.map(\.id))
        #expect(answers == ids.map(grid.contains))
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(!source.isPinned(ConversationID("conv_austin")))
    }

    @Test func inboxOwnedRowsTrueAndFalseAndStaleRowsMatchModel() throws {
        let suite = "cmux.tests.homeIsPinned.inbox.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = HomeUnreadWithoutModelTests.Calls()
        let listed = HomeUnreadWithoutModelTests.rows()
        let inbox = HomeInboxSource(owners: ["local"])
        let rowCalls = RowCalls()
        let source = HomeSidebarSource(store: HomePinStore(defaults: defaults), inboxes: [inbox], account: { "acct" },
                                       rows: { rowCalls.count += 1; return listed },
                                       me: { HomeUnreadWithoutModelTests.me.id }, contacts: { calls.contacts += 1; return [] },
                                       chiefAvatars: { calls.avatars += 1; return [:] })
        source.reloadPins()
        // Local pins before inbox arrives: austin will be overridden by owned.pinned == false; joker stays unowned.
        source.setPinned(true, ConversationID("conv_austin"))
        source.setPinned(true, ConversationID("conv_joker"))

        inbox.accept(try Self.inboxReply([
            (id: "conv_leo", pinned: true),
            (id: "conv_austin", pinned: false),
            (id: "conv_stale", pinned: true),
        ]))

        rowCalls.count = 0
        let ids = listed.map(\.id) + [ConversationID("conv_stale"), ConversationID("conv_unknown")]
        let answers = ids.map(source.isPinned)
        #expect(calls.contacts == 0 && calls.avatars == 0, "isPinned built the list's display model")
        #expect(rowCalls.count == 1, "isPinned should reuse the cached lookup within a pass")

        let grid = Set(source.model().pinned.map(\.id))
        #expect(answers == ids.map(grid.contains))
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(!source.isPinned(ConversationID("conv_austin")))
        #expect(source.isPinned(ConversationID("conv_joker")))
        #expect(!source.isPinned(ConversationID("conv_stale")))

        // Updating the inbox invalidates the cache immediately.
        inbox.accept(try Self.inboxReply([
            (id: "conv_leo", pinned: false),
            (id: "conv_austin", pinned: true),
        ]))
        let updatedAnswers = ids.map(source.isPinned)
        let updatedGrid = Set(source.model().pinned.map(\.id))
        #expect(updatedAnswers == ids.map(updatedGrid.contains))
        #expect(!source.isPinned(ConversationID("conv_leo")))
        #expect(source.isPinned(ConversationID("conv_austin")))
    }

    @Test func hiddenRowsWhereShowsIsFalseAreNotPinned() throws {
        let suite = "cmux.tests.homeIsPinned.hidden.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let listed = HomeUnreadWithoutModelTests.rows()
        let inbox = HomeInboxSource(owners: ["local"])
        let source = HomeSidebarSource(store: HomePinStore(defaults: defaults), inboxes: [inbox], account: { "acct" },
                                       rows: { listed },
                                       me: { HomeUnreadWithoutModelTests.me.id }, contacts: { [] })
        source.reloadPins()
        source.setPinned(true, ConversationID("conv_joker"))
        inbox.accept(try Self.inboxReply([
            (id: "conv_leo", pinned: true),
            (id: "conv_austin", pinned: true),
        ]))

        // Prime cache while rows are still visible.
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(source.isPinned(ConversationID("conv_joker")))

        // Hide both an inbox-owned pinned row and a locally pinned row so shows(row) is false.
        #expect(source.hide(ConversationID("conv_leo")))
        #expect(source.hide(ConversationID("conv_joker")))

        let ids = listed.map(\.id)
        let answers = ids.map(source.isPinned)
        let grid = Set(source.model().pinned.map(\.id))
        #expect(answers == ids.map(grid.contains))
        #expect(!source.isPinned(ConversationID("conv_leo")))
        #expect(!source.isPinned(ConversationID("conv_joker")))
        #expect(source.isPinned(ConversationID("conv_austin")))

        // Unhiding invalidates the cache and restores pinned state.
        source.unhide(ConversationID("conv_leo"))
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(ids.map(source.isPinned) == ids.map(Set(source.model().pinned.map(\.id)).contains))
    }

    @Test func multiInboxParityMatchesModelPinned() throws {
        let suite = "cmux.tests.homeIsPinned.multiInbox.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = HomeUnreadWithoutModelTests.Calls()
        let listed = HomeUnreadWithoutModelTests.rows()
        let local = HomeInboxSource(owners: ["local"])
        let cloud = HomeInboxSource(owners: ["cloud"])
        let rowCalls = RowCalls()
        let source = HomeSidebarSource(store: HomePinStore(defaults: defaults), inboxes: [local, cloud], account: { "acct" },
                                       rows: { rowCalls.count += 1; return listed },
                                       me: { HomeUnreadWithoutModelTests.me.id }, contacts: { calls.contacts += 1; return [] },
                                       chiefAvatars: { calls.avatars += 1; return [:] })
        source.reloadPins()
        source.setPinned(true, ConversationID("conv_joker"))

        // Same ids present in both inboxes with disagreeing pinned flags, plus stale ids absent from listed().
        local.accept(try Self.inboxReply([
            (id: "conv_leo", pinned: false),
            (id: "conv_austin", pinned: true),
            (id: "conv_muted", pinned: false),
            (id: "conv_stale_local", pinned: true),
        ]))
        cloud.accept(try Self.inboxReply([
            (id: "conv_leo", pinned: true),
            (id: "conv_austin", pinned: false),
            (id: "conv_stale_cloud", pinned: true),
        ]))

        rowCalls.count = 0
        let ids = listed.map(\.id) + [
            ConversationID("conv_stale_local"),
            ConversationID("conv_stale_cloud"),
            ConversationID("conv_unknown"),
        ]
        let answers = ids.map(source.isPinned)
        #expect(calls.contacts == 0 && calls.avatars == 0, "isPinned built the list's display model")
        #expect(rowCalls.count == 1, "isPinned should compute one lookup across all inboxes per pass")

        let grid = Set(source.model().pinned.map(\.id))
        #expect(answers == ids.map(grid.contains))
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(source.isPinned(ConversationID("conv_austin")))
        #expect(source.isPinned(ConversationID("conv_joker")))
        #expect(!source.isPinned(ConversationID("conv_muted")))
        #expect(!source.isPinned(ConversationID("conv_stale_local")))
        #expect(!source.isPinned(ConversationID("conv_stale_cloud")))
    }
}
