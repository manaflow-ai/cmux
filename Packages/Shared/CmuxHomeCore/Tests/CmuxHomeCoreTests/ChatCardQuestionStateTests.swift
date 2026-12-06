import CmuxHomeCore
import Testing

/// At most one question card is open in a chat: the newest, until the person replies; a newer question closes
/// the older ones, and a reply answers only the newest.
@Suite struct ChatCardQuestionStateTests {
    static func question(_ id: String) -> ChatCardQuestion {
        ChatCardQuestion(id: id, question: "Buy?", reason: .money, options: [.init(label: "Buy it", reply: "buy"), .init(label: "Skip")])
    }

    typealias Key = ChatCardQuestionState.Key

    @Test func theNewestQuestionIsOpen() {
        let states = ChatCardQuestionState.states([(false, "", [Self.question("a")])])
        #expect(states == [Key(message: 0, id: "a"): .open])
    }

    @Test func aNewerQuestionReplacesTheOlder() {
        let states = ChatCardQuestionState.states([
            (false, "", [Self.question("a")]),
            (false, "", [Self.question("b")]),
        ])
        #expect(states[Key(message: 0, id: "a")] == .replaced)
        #expect(states[Key(message: 1, id: "b")] == .open)
        #expect(states.values.filter { $0 == .open }.count == 1)
    }

    @Test func twoQuestionsInOneMessageLeaveOneOpen() {
        let states = ChatCardQuestionState.states([(false, "", [Self.question("a"), Self.question("b")])])
        #expect(states[Key(message: 0, id: "a")] == .replaced)
        #expect(states[Key(message: 0, id: "b")] == .open)
    }

    @Test func aReplyChoosesAnOption() {
        let states = ChatCardQuestionState.states([
            (false, "", [Self.question("a")]),
            (true, "  BUY ", []),
        ])
        #expect(states[Key(message: 0, id: "a")] == .answered(choice: "Buy it"))
    }

    @Test func aReplyInOwnWordsAnswersWithoutAChoice() {
        let states = ChatCardQuestionState.states([
            (false, "", [Self.question("a")]),
            (true, "not now", []),
            (false, "ok", []),
        ])
        #expect(states[Key(message: 0, id: "a")] == .answered(choice: nil))
    }

    @Test func aQuestionAfterTheReplyIsOpen() {
        let states = ChatCardQuestionState.states([
            (false, "", [Self.question("a")]),
            (true, "skip", []),
            (false, "", [Self.question("b")]),
        ])
        #expect(states[Key(message: 0, id: "a")] == .answered(choice: "Skip"))
        #expect(states[Key(message: 2, id: "b")] == .open)
    }
}
