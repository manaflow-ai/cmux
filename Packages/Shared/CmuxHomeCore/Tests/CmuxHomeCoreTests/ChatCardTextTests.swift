import CmuxHomeCore
import Testing

/// A message's ```cmux-card fences become cards between its words; a refused or unclosed fence stays as written.
@Suite struct ChatCardTextTests {
    static let screen = #"{"card":"screen","machine":"cmux-lawrence-2"}"#

    @Test func aCardBetweenWords() {
        let text = ChatCardText("Grants are in.\n\n```cmux-card\n\(Self.screen)\n```\n\nIt shows Icon Composer.")
        #expect(text.segments.count == 3)
        #expect(text.segments.first == .text("Grants are in."))
        #expect(text.segments.last == .text("It shows Icon Composer."))
        #expect(text.cards.map(\.kind) == ["screen"])
        #expect(text.fallback == "Grants are in.\nScreen Sharing: [cmux-lawrence-2](vnc://cmux-lawrence-2)\nIt shows Icon Composer.")
    }

    @Test func aCardAlone() {
        let text = ChatCardText("~~~~ cmux-card\n\(Self.screen)\n~~~~")
        #expect(text.segments.count == 1)
        #expect(text.hasCards)
    }

    @Test func aRefusedFenceStaysCode() {
        let raw = "Before\n```cmux-card\n{\"card\":\"screen\",\"machine\":\"my mac\"}\n```"
        let text = ChatCardText(raw)
        #expect(!text.hasCards)
        #expect(text.fallback == raw)
    }

    @Test func anUnclosedFenceStaysCode() {
        let raw = "```cmux-card\n\(Self.screen)"
        #expect(ChatCardText(raw).segments == [.text(raw)])
    }

    @Test func anotherFenceIsNoCard() {
        let raw = "```json\n\(Self.screen)\n```"
        #expect(ChatCardText(raw).segments == [.text(raw)])
    }

    @Test func aShorterCloserDoesNotClose() {
        let raw = "````cmux-card\n\(Self.screen)\n```\n"
        #expect(!ChatCardText(raw).hasCards)
    }
}
