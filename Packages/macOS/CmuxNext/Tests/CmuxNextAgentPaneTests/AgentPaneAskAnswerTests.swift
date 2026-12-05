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
    private static let environment = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                                       home: URL(fileURLWithPath: "/tmp/acpmux-home"), socketPath: socket,
                                                       daemonArguments: [], childEnvironment: [:])

    /// A host whose daemon listens on `socket`.
    private actor Host: AgentPaneHostProviding {
        let socket: String?
        let environment: AcpmuxEnvironment
        init(socket: String?, environment: AcpmuxEnvironment) { (self.socket, self.environment) = (socket, environment) }
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
        func answerEnvironment(socket: String) async -> AcpmuxEnvironment? {
            socket == self.socket ? environment : nil
        }
    }

    /// acpmux as the answerer sees it: the asks pending, and every read and answer.
    private final class Answerer: AgentAskAnswering {
        var pending: [String: AgentPendingAsk] = [:]
        var reads: [String] = []
        var answers: [(session: String, permission: String, allow: Bool)] = []

        func pendingAsk(session: String, permission: String) async -> AgentPendingAsk? {
            reads.append("\(session) \(permission)")
            return pending["\(session) \(permission)"]
        }

        /// The ask leaves between the read and the answer (answered elsewhere, withdrawn).
        var goneBeforeAnswer = false

        func answerOnce(_ approval: AgentApproval, allow: Bool, spend: @MainActor () -> Bool) async -> Bool {
            let key = "\(approval.session) \(approval.permission)"
            if goneBeforeAnswer { pending[key] = nil }
            guard pending[key] != nil, spend() else { return false }
            pending[key] = nil
            answers.append((approval.session, approval.permission, allow))
            return true
        }

        /// Questions pending, by `session permission`: the request acpmux holds.
        var questions: [String: [String: Any]] = [:]
        var replies: [(session: String, permission: String, reply: String)] = []

        func pendingQuestion(session: String, permission: String) async -> AgentPendingQuestion? {
            reads.append("\(session) \(permission)")
            guard let request = questions["\(session) \(permission)"],
                  let json = AcpmuxSecretKey.canonicalJSON(request), let digest = AcpmuxSecretKey.canonicalDigest(request) else { return nil }
            return AgentPendingQuestion(requestJSON: json, digest: digest)
        }

        func answerQuestion(_ reply: AgentPaneQuestionReply, spend: @MainActor () -> Bool) async -> Bool {
            let key = "\(reply.input.sessionId) \(reply.input.permissionId)"
            if goneBeforeAnswer { questions[key] = nil }
            guard let request = questions[key], AcpmuxSecretKey.canonicalDigest(request) == reply.input.requestDigest,
                  spend() else { return false }
            questions[key] = nil
            replies.append((reply.input.sessionId, reply.input.permissionId, reply.canonicalJSON))
            return true
        }
    }

    private final class Clock { var now: TimeInterval = 100 }

    /// A home (no chat of its own) on this Mac's acpmux, and acpmux with one ask of `tests` open.
    private static func home(chat: String? = nil, socket: String? = socket) -> (AgentPaneModel, Answerer, Clock) {
        let clock = Clock()
        let model = AgentPaneModel(host: Host(socket: socket, environment: environment), sessionId: chat,
                                   transport: AgentPaneTransport(gestures: AgentPaneUserGestures(now: { clock.now })))
        model.transport.acpmuxSocket = socket
        let answerer = Answerer()
        answerer.pending["local/tests p1"] = AgentPendingAsk(
            approval: AgentApproval(session: "local/tests", permission: "p1", digest: "d1", summary: "Run the tests"),
            allowOnce: "allow_once", denyOnce: "reject_once")
        return (model, answerer, clock)
    }

    private static func ask(_ session: String = "tests", _ permission: String = "p1", option: String) -> AgentPaneAskAnswer {
        AgentPaneAskAnswer(["sessionId": session, "permissionId": permission, "optionId": option])!
    }

    private static func send(_ ask: AgentPaneAskAnswer, _ model: AgentPaneModel, _ answerer: Answerer) async -> [String: Any] {
        await ask.respond(in: model) { _ in answerer }
    }

    private static func code(_ reply: [String: Any]) -> String? {
        reply["ok"] as? Bool == true ? nil : (reply["error"] as? [String: Any])?["code"] as? String
    }

    @Test func aClickAnswersThatAsksOwnAllowOrDenyOnceOnThisMacsAcpmux() async {
        #expect(AgentPageOps.all.contains("cmux.agent.chat.asks.answer"))
        let (model, answerer, _) = Self.home()
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == nil)
        #expect(answerer.answers.map { "\($0.session) \($0.permission) \($0.allow)" } == ["local/tests p1 true"])
        // A deny, named by its bare id or `local/`, is the deny once.
        answerer.pending["local/tests p2"] = AgentPendingAsk(
            approval: AgentApproval(session: "local/tests", permission: "p2", digest: "d2", summary: "Delete the cache"),
            allowOnce: "allow_once", denyOnce: "reject_once")
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask("local/tests", "p2", option: "reject_once"), model, answerer)) == nil)
        #expect(answerer.answers.last.map { "\($0.permission) \($0.allow)" } == "p2 false")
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

    /// Typing after a click records a new grant, but not a new click: the click that answered
    /// one ask answers no other.
    @Test func typingAfterTheClickDoesNotLetItAnswerAgain() async {
        let (model, answerer, _) = Self.home()
        answerer.pending["local/tests p2"] = AgentPendingAsk(
            approval: AgentApproval(session: "local/tests", permission: "p2", digest: "d2", summary: "Delete the cache"),
            allowOnce: "allow_once", denyOnce: "reject_once")
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == nil)
        model.transport.gestures.record()
        #expect(Self.code(await Self.send(Self.ask("tests", "p2", option: "allow_once"), model, answerer)) == "refused")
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

    /// An ask that leaves between the read and the answer is refused, and the click stays for the
    /// next answer.
    @Test func anAskGoneBeforeTheAnswerLeavesTheClick() async {
        let (model, answerer, _) = Self.home()
        model.transport.gestures.record(click: true)
        answerer.goneBeforeAnswer = true
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == "refused")
        #expect(model.transport.gestures.hasFreshAnswerGesture)
        answerer.goneBeforeAnswer = false
        answerer.pending["local/tests p2"] = AgentPendingAsk(
            approval: AgentApproval(session: "local/tests", permission: "p2", digest: "d2", summary: "Delete the cache"),
            allowOnce: "allow_once", denyOnce: "reject_once")
        #expect(Self.code(await Self.send(Self.ask("tests", "p2", option: "allow_once"), model, answerer)) == nil)
        #expect(answerer.answers.map(\.permission) == ["p2"])
    }

    /// A deny is the ask's reject once only: an ask that offers only Always deny has no deny
    /// here (``AcpmuxPermissionPrompt/onceOption(allow:offered:)``), so its chat's card answers it.
    @Test func aDenyIsRejectOnceNeverRejectAlways() {
        let options: [[String: Any]] = [["optionId": "yes", "kind": "allow_once"], ["optionId": "never", "kind": "reject_always"]]
        #expect(AcpmuxPermissionPrompt.onceOption(allow: true, offered: options) == "yes")
        #expect(AcpmuxPermissionPrompt.onceOption(allow: false, offered: options) == nil)
        #expect(AcpmuxPermissionPrompt.option(allow: false, offered: options) == "never", "the banner's mapping, unchanged")
    }

    /// A banner's Always allow is the prompt's one `allow_always`: none offered, or two, is no
    /// Always allow (``AcpmuxPermissionPrompt/alwaysOption(offered:)``).
    @Test func aBannersAlwaysAllowIsThePromptsOneAllowAlways() {
        let once: [[String: Any]] = [["optionId": "yes", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]]
        #expect(AcpmuxPermissionPrompt.alwaysOption(offered: once) == nil)
        let always = once + [["optionId": "always", "kind": "allow_always"]]
        #expect(AcpmuxPermissionPrompt.alwaysOption(offered: always) == "always")
        #expect(AcpmuxPermissionPrompt.alwaysOption(offered: always + [["optionId": "twice", "kind": "allow_always"]]) == nil)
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

    private static func reply(_ answer: String, session: String = "tests", permission: String = "q1") -> AgentPaneAskAnswer {
        AgentPaneAskAnswer(["sessionId": session, "permissionId": permission, "optionId": "yes",
                            "answers": ["Remove the two stale worktrees?": answer]])!
    }

    /// Leo (2026-11-10): "this is unusable to respond to i necessarily have to open... this is bad
    /// ui". Another chat's question is answered in place, a choice or a typed answer, validated
    /// against the request acpmux holds. Like the chat's own card it needs no click (cmux#74936):
    /// a key, or a click older than the answer window, answers it as a Send would.
    @Test func anotherChatsQuestionIsAnsweredWithAChoiceOrATypedAnswerWithoutAClick() async {
        let (model, answerer, clock) = Self.home()
        answerer.questions["local/tests q1"] = Self.cleanup
        answerer.questions["local/tests q2"] = Self.cleanup
        model.transport.gestures.record(click: true)
        #expect(Self.code(await Self.send(Self.reply("Remove both (Recommended)"), model, answerer)) == nil)
        #expect(answerer.replies.map { "\($0.session) \($0.permission)" } == ["local/tests q1"])
        #expect(answerer.replies.first?.reply == AcpmuxSecretKey.canonicalJSON(
            ["optionId": "yes", "answers": ["Remove the two stale worktrees?": "Remove both (Recommended)"]]))
        #expect(!model.transport.gestures.isAvailable, "the answer spent the gesture behind it, as a Send does")
        model.transport.gestures.record()
        clock.now += AgentPaneUserGestures.answerWindow + 5
        #expect(Self.code(await Self.send(Self.reply("Keep the newer one", permission: "q2"), model, answerer)) == nil, "a key, Other")
        #expect(answerer.replies.count == 2)
        #expect(Self.code(await Self.send(Self.reply("Leave them", permission: "q2"), model, answerer)) == "refused", "answered already")
    }

    /// A reply the question does not take (no answer for its item, the deny option, an ask that is
    /// a tool permission or no longer pending) is refused, sends nothing, and leaves the click.
    @Test func aReplyTheQuestionDoesNotTakeIsRefusedAndKeepsTheClick() async {
        let (model, answerer, _) = Self.home()
        answerer.questions["local/tests q1"] = Self.cleanup
        model.transport.gestures.record(click: true)
        let wrongItem = AgentPaneAskAnswer(["sessionId": "tests", "permissionId": "q1", "optionId": "yes", "answers": ["Other?": "x"]])!
        let deny = AgentPaneAskAnswer(["sessionId": "tests", "permissionId": "q1", "optionId": "no",
                                       "answers": ["Remove the two stale worktrees?": "Leave them"]])!
        #expect(Self.code(await Self.send(wrongItem, model, answerer)) == "refused")
        #expect(Self.code(await Self.send(deny, model, answerer)) == "refused")
        #expect(Self.code(await Self.send(Self.reply("Leave them", permission: "p1"), model, answerer)) == "refused", "a tool permission")
        #expect(Self.code(await Self.send(Self.reply("Leave them", permission: "gone"), model, answerer)) == "refused")
        answerer.goneBeforeAnswer = true
        #expect(Self.code(await Self.send(Self.reply("Leave them"), model, answerer)) == "refused", "answered elsewhere meanwhile")
        #expect(answerer.replies.isEmpty)
        #expect(model.transport.gestures.hasFreshAnswerGesture)
    }

    /// A question reply needs no click, but is this op's only for another chat on this pane's own
    /// acpmux: the pane's own chat and a peer's are `unsupported`, so the page opens them. A tool
    /// permission still needs the person's fresh click.
    @Test func aQuestionReplyNeedsNoClickButAnotherLocalChat() async {
        let (model, answerer, _) = Self.home()
        answerer.questions["local/tests q1"] = Self.cleanup
        #expect(Self.code(await Self.send(Self.ask(option: "allow_once"), model, answerer)) == "refused", "a tool permission, no click")
        #expect(answerer.reads.isEmpty)
        let (own, _, _) = Self.home(chat: "tests")
        #expect(Self.code(await Self.send(Self.reply("Leave them"), own, answerer)) == "unsupported")
        #expect(Self.code(await Self.send(Self.reply("Leave them", session: "build-box/tests"), model, answerer)) == "unsupported")
        #expect(answerer.replies.isEmpty && answerer.reads.isEmpty)
        #expect(Self.code(await Self.send(Self.reply("Leave them"), model, answerer)) == nil, "no click")
        #expect(answerer.replies.map(\.permission) == ["q1"])
    }

    /// The op takes a chat, an ask and an option, and for a question its answers (an object, not
    /// empty) and optional annotations (an object); nothing else.
    @Test func theRequestIsThreeIdsAndAQuestionsAnswers() {
        let valid: [String: Any] = ["sessionId": "tests", "permissionId": "p1", "optionId": "allow_once"]
        #expect(AgentPaneRequest(body: ["method": "chat.asks.answer", "params": valid]) == .asksAnswer(Self.ask(option: "allow_once")))
        let answered = valid.merging(["answers": ["Q?": "A"], "annotations": ["Q?": ["notes": "n"]]]) { $1 }
        #expect(AgentPaneAskAnswer(answered)?.reply == AcpmuxSecretKey.canonicalJSON(
            ["optionId": "allow_once", "answers": ["Q?": "A"], "annotations": ["Q?": ["notes": "n"]]]))
        for params in [
            valid.merging(["answers": [String: Any]()]) { $1 },
            valid.merging(["answers": "A"]) { $1 },
            valid.merging(["annotations": ["Q?": ["notes": "n"]]]) { $1 },
            valid.merging(["answers": ["Q?": "A"], "annotations": "n"]) { $1 },
            valid.merging(["answers": ["Q?": "A"], "extra": 1]) { $1 },
            valid.filter { $0.key != "optionId" },
            valid.merging(["permissionId": ""]) { $1 },
            valid.merging(["sessionId": String(repeating: "a", count: 257)]) { $1 },
            valid.merging(["optionId": 1]) { $1 },
        ] {
            #expect(AgentPaneRequest(body: ["method": "chat.asks.answer", "params": params]) == .unsupported("chat.asks.answer"))
        }
    }
}
