import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The home's inbox answers another chat's ask in place (`chat.asks.answer`, ``AgentPaneAskAnswer``).
/// Leo (2026-10-26): "that we don't accidentally soft lock or hard lock or, like, goodness forbid,
/// um, send, like, an incorrect thing". So it answers only on the person's own fresh click, once per
/// click, an ask still pending in another chat on this pane's own acpmux, with that ask's allow once
/// or deny once, and nothing else.
@MainActor
struct AgentPaneAskAnswerTests {
    private static let socket = "/tmp/acpmux-main.sock"
                                                       home: URL(fileURLWithPath: "/tmp/acpmux-home"), socketPath: socket,
                                                       daemonArguments: [], childEnvironment: [:])

    /// A host whose daemon listens on `socket`.
    private actor Host: AgentPaneHostProviding {
        let socket: String?
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class Clock { var now: TimeInterval = 100 }

    private static func code(_ reply: [String: Any]) -> String? {
        reply["ok"] as? Bool == true ? nil : (reply["error"] as? [String: Any])?["code"] as? String
    }

    /// No click, a click too old, a keystroke, and a second answer on one click answer nothing,
    /// and none of them reads acpmux either.
    @Test func onlyAFreshClickAnswersAndEachClickAnswersOnce() async {
        let (model, answerer, clock) = Self.home()
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == "refused", "no gesture")
        model.transport.gestures.record()
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == "refused", "a keystroke")
        model.transport.gestures.record(click: true)
        clock.now += AgentPaneUserGestures.answerWindow + 0.1
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == "refused", "a stale click")
        #expect(answerer.reads.isEmpty && answerer.answers.isEmpty)
        model.transport.gestures.record(click: true)
        answerer.pending["local/tests p2"] = answerer.pending["local/tests p1"].map {
            var next = $0
            next.approval.permission = "p2"
            return next
        }
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == nil)
        #expect(Self.code(await Self.send(Self.ask("tests", "p2", option: "allow_once"), model, answerer)) == "refused", "the same click")
        #expect(answerer.answers.count == 1)
    }

    /// A refusal (an ask no longer pending, an option it does not offer) leaves the click, so the
    /// row or the chat's card can still answer with it.
    @Test func aRefusalDoesNotSpendTheClick() async {
        let (model, answerer, _) = Self.home()
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask("tests", "gone", option: "allow_once"), model, answerer)) == "refused")
        #expect(Self.code(await Self.send(Self.ask(option: "allow_always"), model, answerer)) == "refused")
        #expect(Self.code(await Self.send(Self.ask(option: "reject_once"), model, answerer)) == nil)
        #expect(answerer.answers.map { "\($0.permission) \($0.allow)" } == ["p1 false"])
    }

    /// An option that is not the ask's allow once or deny once (Always allow, another option, an
    /// option of another ask) and an ask no longer pending answer nothing.
    @Test func onlyTheAsksOneClickOptionsAndOnlyWhileItIsPending() async {
        let (model, answerer, _) = Self.home()
        for option in ["allow_always", "reject_always", "p9-yes"] {
            model.transport.gestures.record(click: true)
            #expect(Self.code(await Self.send(Self.ask(option: option), model, answerer)) == "refused", "\(option)")
        }
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask("tests", "gone", option: "allow_once"), model, answerer)) == "refused")
        #expect(answerer.answers.isEmpty)
        #expect(answerer.pending["local/tests p1"] != nil, "the ask still waits for its own answer")
    }

    /// The pane's own chat (its card answers it), a chat another computer's daemon holds, a pane
    /// on another machine, and a chat on another daemon are not this op's: `unsupported`, so the
    /// page opens the chat, and nothing is read or answered.
    @Test func otherChatsOnThisPanesOwnAcpmuxOnly() async {
        let (own, answerer, _) = Self.home(chat: "tests")
        own.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), own, answerer)) == "unsupported", "the chat itself")
        #expect(Self.code(await Self.send(Self.ask("local/tests", "p1", option: "allow_once"), own, answerer)) == "unsupported")
        let (home, _, _) = Self.home()
        home.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask("build-box/tests", "p1", option: "allow_once"), home, answerer)) == "unsupported", "a peer's chat")
        home.remoteChat = true
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), home, answerer)) == "unsupported", "another machine's pane")
        let (elsewhere, _, _) = Self.home(socket: "/tmp/acpmux-chief.sock")
        elsewhere.transport.acpmuxSocket = Self.socket
        elsewhere.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), elsewhere, answerer)) == "unsupported", "another daemon")
        #expect(answerer.reads.isEmpty && answerer.answers.isEmpty)
    }

    /// A question another chat asks (Claude Code's AskUserQuestion), as acpmux holds it: "Remove
    /// both (Recommended)" or "Leave them", Other allowed.
    private static let cleanup: [String: Any] = {
        let item: [String: Any] = ["id": "q", "header": "Cleanup", "prompt": "Remove the two stale worktrees?", "allowsOther": true,
                                   "options": [["id": "remove", "label": "Remove both (Recommended)"], ["id": "leave", "label": "Leave them"]]]
        return ["options": [["optionId": "yes", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]],
                "toolCall": ["toolCallId": "call", "_meta": ["acpmux": ["question": ["harness": "claude", "items": [item]]],
                                                              "claude": ["tool": "AskUserQuestion"]]]]
    }()

    /// A question reply needs the same fresh click, and is this op's only for another chat on this
    /// pane's own acpmux: the pane's own chat and a peer's are `unsupported`, so the page opens them.
    @Test func aQuestionReplyNeedsAClickAndAnotherLocalChat() async {
        let (model, answerer, _) = Self.home()
        answerer.questions["local/tests q1"] = Self.cleanup
        #expect(Self.code(await Self.send(Self.reply("Leave them"), model, answerer)) == "refused", "no click")
        model.transport.gestures.record()
        #expect(Self.code(await Self.send(Self.reply("Leave them"), model, answerer)) == "refused", "a keystroke")
        let (own, _, _) = Self.home(chat: "tests")
        own.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.reply("Leave them"), own, answerer)) == "unsupported")
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.reply("Leave them", session: "build-box/tests"), model, answerer)) == "unsupported")
        #expect(answerer.replies.isEmpty && answerer.reads.isEmpty)
    }

}
