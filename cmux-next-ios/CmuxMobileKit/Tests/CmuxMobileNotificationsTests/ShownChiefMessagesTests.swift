import Foundation
import Testing
@testable import CmuxMobileNotifications

/// What Chief's notifications said, kept by the service extension for the app to open on
/// (``ShownChiefMessages``).
@Suite struct ShownChiefMessagesTests {
    private func push(_ id: String, kind: PushKind = .chief, body: String? = "The build passed.", previews: Bool = true,
                      postedAt: Int? = 1_000) -> [AnyHashable: Any] {
        PushPayload(mac: "MAC-A", macName: "Mac", kind: kind, eventId: id, conversationId: "c", body: body, previews: previews,
                    postedAt: postedAt).userInfo
    }

    @Test func aShownChiefMessageIsKeptForItsAccountOldestFirst() {
        let shown = ShownChiefMessages(store: PushMemoryStore())
        shown.record(userInfo: push("2", body: "Second", postedAt: 2_000), user: "u")
        shown.record(userInfo: push("1", body: "First", postedAt: 1_000), user: "u")
        // The same notification served twice is one message.
        shown.record(userInfo: push("1", body: "First", postedAt: 1_000), user: "u")
        #expect(shown.messages(user: "u").map(\.text) == ["First", "Second"])
        #expect(shown.messages(user: "u").first?.postedAt == Date(timeIntervalSince1970: 1_000), "the Mac stamps seconds")
        #expect(shown.messages(user: "u").first?.mac == "mac-a")
        #expect(shown.messages(user: "someone else").isEmpty)
    }

    @Test func nothingElseIsKept() {
        let shown = ShownChiefMessages(store: PushMemoryStore())
        shown.record(userInfo: push("a", kind: .completed), user: "u")
        shown.record(userInfo: push("b", previews: false), user: "u")
        shown.record(userInfo: push("c", body: nil), user: "u")
        shown.record(userInfo: push("d"), user: nil)
        shown.record(userInfo: [:], user: "u")
        #expect(shown.messages(user: "u").isEmpty)
    }

    @Test func theListIsBoundedAndForgottenOnceRead() {
        let shown = ShownChiefMessages(store: PushMemoryStore())
        for index in 1...(ShownChiefMessages.limit + 5) { shown.record(userInfo: push("e\(index)", postedAt: index), user: "u") }
        #expect(shown.messages(user: "u").count == ShownChiefMessages.limit)
        #expect(shown.messages(user: "u").first?.eventID == "e6", "the newest stay")

        shown.forget(mac: "other", through: .distantFuture)
        #expect(shown.messages(user: "u").count == ShownChiefMessages.limit)
        shown.forget(mac: "MAC-A", through: Date(timeIntervalSince1970: 50))
        #expect(shown.messages(user: "u").map(\.eventID) == ["e51", "e52", "e53", "e54", "e55"], "one shown after the read stays")
        shown.removeAll()
        #expect(shown.messages(user: "u").isEmpty)
    }
}
