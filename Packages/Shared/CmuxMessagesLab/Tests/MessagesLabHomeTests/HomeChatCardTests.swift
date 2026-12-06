import AppKit
@testable import CmuxHomeCore
import CmuxHomeRender
import Foundation
import Testing
@testable import MessagesLabHome

/// The Chief's chat cards in the Home transcript (docs/cmux-next/chat-cards.md): a ```cmux-card fence in a
/// Chief message is a card, a click on a question card's option sends its reply as the person's message, and
/// the newest question is the only one whose buttons work (Lawrence 2026-12-06: "askuserquestion tool too, iff
/// used super sparsely").
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct HomeChatCardTests {
    static let question = """
        One thing needs you.

        ```cmux-card
        {"card":"question","id":"mobbin","question":"Buy Mobbin for the design gallery?","reason":"money","options":[{"label":"Buy it","reply":"buy Mobbin"},{"label":"Skip","reply":"skip Mobbin"}]}
        ```
        """

    func shown(_ key: IdempotencyKey, in rig: HomeChatRig) throws -> MessagesLabHome.Message {
        let item = try #require(rig.store.transcript(for: HomeChatRig.conversation).first { $0.key == key })
        let id = HomeMapping.id(item, aliases: rig.view.projection.aliases)
        return try #require(rig.view.controller.store?.state.conversation.messages.first { $0.id == id })
    }

    func card(_ message: MessagesLabHome.Message) -> (HomeCardPayload, MessagesLabHome.PartRef)? {
        for (index, part) in message.parts.enumerated() {
            if case .custom(let custom) = part, let payload = HomeCardRowProvider.payload(custom) {
                return (payload, MessagesLabHome.PartRef(messageId: message.id, partIndex: index))
            }
        }
        return nil
    }

    func post(_ text: String, in rig: HomeChatRig) async throws -> IdempotencyKey {
        let key = IdempotencyKey("card-\(UUID().uuidString)")
        #expect(await rig.post(text, key: key))
        rig.view.projection.refresh()
        rig.frame()
        return key
    }

    @Test func aCardFenceIsACardAndTheTextAroundItStaysText() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let message = try shown(try await post(Self.question, in: rig), in: rig)
        let (payload, _) = try #require(card(message))
        #expect(payload.card?.kind == "question")
        #expect(payload.live.question == .open)
        let texts = message.parts.compactMap { if case let .text(t, _) = $0 { t } else { nil } }
        #expect(texts.joined().contains("One thing needs you."))
        #expect(!texts.joined().contains("cmux-card"), "the reader never sees the JSON")
    }

    @Test func aClickOnAnOptionSendsItsReplyAndTheCardSaysWhatWasChosen() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = try await post(Self.question, in: rig)
        let (payload, ref) = try #require(card(try shown(key, in: rig)))
        // The Skip button's center is where a click answers Skip (the layout the row draws).
        let layout = HomeCardLayout(payload, width: 340)
        let skip = try #require(layout.buttons.first { $0.title == "Skip" })
        #expect(layout.action(at: CGPoint(x: skip.frame.midX, y: skip.frame.midY)) == .answer(1))

        rig.view.projection.cardAction(ref, .answer(1))
        await HomeChatRig.until { [store = rig.store] in store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == "skip Mobbin" } }
        #expect(rig.store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == "skip Mobbin" })
        rig.view.projection.refresh()
        let (answered, _) = try #require(card(try shown(key, in: rig)))
        #expect(answered.live.question == .answered(choice: "Skip"))

        // An answered card's buttons do nothing: a second click sends nothing.
        let sent = rig.store.transcript(for: HomeChatRig.conversation).count
        rig.view.projection.cardAction(ref, .answer(0))
        rig.frame()
        #expect(rig.store.transcript(for: HomeChatRig.conversation).count == sent)
    }

    @Test func aNewerQuestionReplacesTheOlderOneSoOnlyOneIsOpen() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let first = try await post(Self.question, in: rig)
        let second = try await post(Self.question.replacingOccurrences(of: "\"mobbin\"", with: "\"mobbin-2\""), in: rig)
        rig.view.projection.refresh()
        let (older, olderRef) = try #require(card(try shown(first, in: rig)))
        let (newer, _) = try #require(card(try shown(second, in: rig)))
        #expect(older.live.question == .replaced)
        #expect(newer.live.question == .open)
        let sent = rig.store.transcript(for: HomeChatRig.conversation).count
        rig.view.projection.cardAction(olderRef, .answer(0))
        rig.frame()
        #expect(rig.store.transcript(for: HomeChatRig.conversation).count == sent, "a replaced question takes no answer")
    }

    @Test func aQuestionForATasteChoiceIsNotACard() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = try await post(Self.question.replacingOccurrences(of: "\"money\"", with: "\"taste\""), in: rig)
        #expect(card(try shown(key, in: rig)) == nil, "the schema refuses it, so the fence stays code")
    }

    @Test func aPageElsewhereLoadsNothingUntilThePersonAsks() async throws {
        let rig = try await HomeChatRig(history: 1)
        defer { rig.stop() }
        let key = try await post("""
            The page.

            ```cmux-card
            {"card":"preview","url":"https://example.com/settings","title":"Settings page"}
            ```
            """, in: rig)
        let (payload, _) = try #require(card(try shown(key, in: rig)))
        #expect(payload.card?.kind == "preview")
        #expect(payload.live.thumbnail == nil && !payload.live.loading, "reading a message makes no request to the sender's site")
        let layout = HomeCardLayout(payload, width: 700)
        #expect(layout.action(at: CGPoint(x: layout.picture.midX, y: layout.picture.midY)) == .thumbnail)
        #expect(layout.buttons.map(\.title) == [CmuxStrings.cardPageOpen])
    }
}
