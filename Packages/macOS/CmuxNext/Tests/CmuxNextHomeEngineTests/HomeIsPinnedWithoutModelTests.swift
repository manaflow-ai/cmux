import CmuxHomeCore
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextTestSupport
import Foundation
import Testing

/// RFD 0226 (Home sidebar, item 6): `HomeSidebarSource.isPinned` answers a menu title or palette state. It built the whole
/// Home model per query (each row's display item, the Chief names); it now answers from the one row, and the answer
/// is the pinned grid's.
@MainActor
@Suite struct HomeIsPinnedWithoutModelTests {
    @Test func isPinnedAsksForNoDisplayInputAndMatchesTheGrid() {
        let suite = "cmux.tests.homeIsPinned.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = HomeUnreadWithoutModelTests.Calls()
        let source = HomeSidebarSource(store: HomePinStore(defaults: defaults), account: { "acct" }, rows: { HomeUnreadWithoutModelTests.rows() },
                                       me: { HomeUnreadWithoutModelTests.me.id }, contacts: { calls.contacts += 1; return [] },
                                       chiefAvatars: { calls.avatars += 1; return [:] })
        source.reloadPins()
        source.setPinned(true, ConversationID("conv_leo"))
        source.setPinned(true, ConversationID("conv_austin"))
        source.setPinned(false, ConversationID("conv_austin"))

        let ids = HomeUnreadWithoutModelTests.rows().map(\.id) + [ConversationID("conv_unknown")]
        let answers = ids.map(source.isPinned)
        #expect(calls.contacts == 0 && calls.avatars == 0, "isPinned built the list's display model")
        let grid = Set(source.model().pinned.map(\.id))
        #expect(answers == ids.map(grid.contains))
        #expect(source.isPinned(ConversationID("conv_leo")))
        #expect(!source.isPinned(ConversationID("conv_austin")))
    }
}
