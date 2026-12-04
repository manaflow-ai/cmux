import CmuxHomeCore
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextTestSupport
import Foundation
import Testing

/// Home's unread conversations (the sidebar's Home item, each Home tab's dot, the Dock count, the Chief item) are read
/// several times in one state, and each read ran the unread rules over every conversation, with the rows encoded for
/// them. The answer is kept with its inputs: after every kind of change it equals the list's own full count, the
/// rules run once per change whatever the size of Home, and a read with nothing changed runs none.
@MainActor
@Suite struct HomeUnreadKeptAnswerTests {
    static let me = Participant(id: ParticipantID("user_me"), kind: .human, displayName: "Me")

    /// The conversations an owner lists, as the store's rows; archived ones are left out as the app's rows leave out
    /// archived Chiefs.
    @MainActor final class Listing {
        var summaries: [CmuxHomeCore.ConversationSummary] = []
        var archived: Set<ConversationID> = []
        private(set) var rows: [InboxRow] = []

        func rebuild() {
            var mirror = HomeMirror()
            _ = mirror.apply(inbox: InboxSnapshot(me: HomeUnreadKeptAnswerTests.me, conversations: summaries, rev: 1))
            rows = mirror.inboxRows(log: IntentLog()).filter { !archived.contains($0.id) }
        }
    }

    static func summary(_ index: Int, read: Bool = false, at base: Date = Date(timeIntervalSince1970: 1_800_000_000))
        -> CmuxHomeCore.ConversationSummary {
        let id = ConversationID("conv_\(index)")
        return CmuxHomeCore.ConversationSummary(
            id: id, participants: [me, Participant(id: ParticipantID("user_\(index)"), kind: .human, displayName: "P\(index)")],
            lastSeq: 5, createdAt: base, updatedAt: base.addingTimeInterval(Double(index)),
            readCursors: read || index.isMultiple(of: 3) ? [me.id: 5] : [:], muted: index.isMultiple(of: 7))
    }

    @Test(arguments: [200, 1_200])
    func theKeptAnswerEqualsTheFullCountAfterEveryKindOfChange(size: Int) throws {
        let suite = "cmux.tests.homeUnreadKept.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pinStore = HomePinStore(defaults: defaults)
        let listing = Listing()
        listing.summaries = (0..<size).map { Self.summary($0) }
        listing.rebuild()
        let source = HomeSidebarSource(store: pinStore, account: { "acct" }, rows: { listing.rows }, me: { Self.me.id }, contacts: { [] })
        source.reloadPins()

        var runs: [String: Int] = [:]
        func check(_ change: String) {
            let before = source.unreadRuleRuns
            let unread = source.unreadConversations
            #expect(unread == source.model().unreadConversations, "\(change): the kept answer is not the list's full count")
            _ = source.unreadConversations
            runs[change] = source.unreadRuleRuns - before
        }

        check("first read")
        listing.summaries.append(Self.summary(size)); listing.rebuild()
        check("new conversation")
        listing.summaries[1] = Self.summary(1, read: true); listing.rebuild()
        check("read")
        source.setMarkedUnread(true, ConversationID("conv_3"))
        check("mark unread")
        source.setPinned(true, ConversationID("conv_4"))
        check("pin")
        listing.archived.insert(ConversationID("conv_2")); listing.rebuild()
        check("archive")
        #expect(source.hide(ConversationID("conv_5")))
        check("delete")
        source.unhide(ConversationID("conv_5"))
        check("undo delete")
        // Another source of the same account changed the marks on the disk: this one reads them again.
        pinStore.save(unreadMarks: [ConversationID("conv_6"), ConversationID("conv_9")], account: "acct")
        source.reloadMarks()
        check("marks restored from disk")
        source.reloadPins()
        check("account reload")
        // The owner's list again (a resync): a new list that replaces the old one.
        listing.summaries = (0..<size).map { Self.summary($0, read: $0.isMultiple(of: 2)) }; listing.rebuild()
        check("resync")

        // One rule run per change, none for the second read of a state: the same for 200 and 1,200 conversations.
        let changed = runs.filter { $0.key != "account reload" }
        #expect(changed.values.allSatisfy { $0 == 1 }, "rule runs per change at \(size) conversations: \(runs)")
        // A reload that read the same marks, pins and deleted conversations changes no input: no run.
        #expect(runs["account reload"] == 0, "a reload that changed nothing ran the rules \(runs["account reload"] ?? -1) times")
    }
}
