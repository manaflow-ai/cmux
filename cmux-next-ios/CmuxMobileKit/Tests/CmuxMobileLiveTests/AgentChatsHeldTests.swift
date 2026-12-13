import CmuxMobileModel
import Foundation
import Testing

/// The Chats list shows what the phone has learned (verifier, 2026-12-13, V7.2; Aziz: never show
/// incorrect data). The rows a list starts from (the ones an earlier open kept) are brought to the
/// list the phone already follows before they are shown.
///
/// Here, not in CmuxMobileModelTests: the kit's macOS step does not run that bundle.
struct AgentChatsHeldTests {
    static func chat(_ id: String, _ title: String? = nil) -> AgentChatListing {
        AgentChatListing(id: id, title: title ?? id, harness: "claude", cwd: "/p", status: "idle", updatedAt: nil, archived: false)
    }

    static func live(_ titles: [String: String]) -> (String) -> AgentChatLive? {
        { id in titles[id].map { AgentChatLive(id: id, title: $0, status: "idle", updatedAt: nil, lastPrompt: nil, archived: false, local: true) } }
    }

    /// Nothing shown yet: the held chats are the list, and the cursor of the rest is not known.
    @Test func withNoRowsTheHeldChatsAreTheList() {
        let held = AgentChatsHeld(chats: [Self.chat("new"), Self.chat("a", "Renamed")], complete: false)
        let laid = held.laid(over: [], live: Self.live([:]))
        #expect(laid.chats.map(\.id) == ["new", "a"])
        #expect(laid.chats[1].title == "Renamed")
        #expect(!laid.keepsCursor)
    }

    /// Rows kept from an earlier open, since when one chat was deleted, one renamed and one
    /// started: the held head takes the head's place (the deleted one is not in it), and the
    /// older rows the list had read stay, with their cursor.
    @Test func keptRowsTakeWhatThePhoneLearned() {
        let rows = [Self.chat("a"), Self.chat("gone"), Self.chat("b"), Self.chat("old-1"), Self.chat("old-2")]
        let held = AgentChatsHeld(chats: [Self.chat("new"), Self.chat("a", "Renamed"), Self.chat("b")], complete: false)
        let laid = held.laid(over: rows, live: Self.live(["old-1": "Old one, renamed"]))
        #expect(laid.chats.map(\.id) == ["new", "a", "b", "old-1", "old-2"])
        #expect(laid.chats.map(\.title) == ["new", "Renamed", "b", "Old one, renamed", "old-2"])
        #expect(laid.keepsCursor)
    }

    /// The phone holds every chat of the Mac: an older row it does not hold is of a chat that is
    /// gone, wherever in the list it was.
    @Test func whenThePhoneHoldsEveryChatARowItDoesNotHoldGoes() {
        let rows = [Self.chat("a"), Self.chat("b"), Self.chat("old-1"), Self.chat("old-gone")]
        let held = AgentChatsHeld(chats: [Self.chat("a"), Self.chat("b")], complete: true)
        let laid = held.laid(over: rows, live: Self.live(["old-1": "old-1"]))
        #expect(laid.chats.map(\.id) == ["a", "b", "old-1"])
        // And a Mac with no chat left shows none.
        #expect(AgentChatsHeld(chats: [], complete: true).laid(over: rows, live: Self.live([:])).chats.isEmpty)
    }

    /// Rows that share no chat with the held head (more new chats than a page): what follows the
    /// head is unknown, so the head is the list and the rest is read again.
    @Test func rowsThatDoNotReachTheHeldHeadAreReplaced() {
        let held = AgentChatsHeld(chats: [Self.chat("x"), Self.chat("y")], complete: false)
        let laid = held.laid(over: [Self.chat("a"), Self.chat("b")], live: Self.live([:]))
        #expect(laid.chats.map(\.id) == ["x", "y"])
        #expect(!laid.keepsCursor)
        // The phone holds no listed chat and cannot say it holds them all: the rows stand.
        let none = AgentChatsHeld(chats: [], complete: false).laid(over: [Self.chat("a")], live: Self.live([:]))
        #expect(none.chats.map(\.id) == ["a"])
        #expect(none.keepsCursor)
    }
}
