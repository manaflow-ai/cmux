import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The phone's in-chat Codex sign-in (CodexSignIn.swift): the card's states over the machine's
/// answers, and the failed turn that offers it.
@MainActor
@Suite struct CodexSignInTests {
    final class Machine {
        var steps: [AgentSignInStep] = []
        var startReply: AgentSignInReply = .code(CodexSignInGallery.sample)
        var finishReply: AgentSignInReply = .signedIn
        var copied: [String] = []
        var opened: [URL] = []

        @MainActor func model() -> CodexSignInModel {
            CodexSignInModel(
                run: { [self] step in
                    steps.append(step)
                    switch step {
                    case .start: return startReply
                    case .finish: return finishReply
                    case .cancel: return .notSignedIn
                    }
                },
                copy: { [self] in copied.append($0) },
                open: { [self] in opened.append($0) }
            )
        }
    }

    @Test func oneTapShowsTheCodeCopiesItOpensThePageAndEndsSignedIn() async {
        let machine = Machine()
        let model = machine.model()
        #expect(model.state == .offer)
        await model.start()
        #expect(machine.steps == [.start, .finish(loginID: "gallery-login")])
        #expect(machine.copied == ["ABCD-1234"])
        #expect(machine.opened == [URL(string: "https://auth.openai.com/codex/device")!])
        #expect(model.state == .signedIn)
    }

    /// Each way it stops reads as the Mac's card words it, with Retry unless trying again can't help.
    @Test(arguments: [
        (AgentSignInReply.refused(.expired), AgentSignInFailure.expired, true),
        (.refused(.denied), .denied, true),
        (.refused(.deviceAuthOff), .deviceAuthOff, true),
        (.notSignedIn, .failed, true),
    ])
    func theWaitEndsWithItsReason(reply: AgentSignInReply, failure: AgentSignInFailure, retries: Bool) async {
        let machine = Machine()
        machine.finishReply = reply
        let model = machine.model()
        await model.start()
        #expect(model.state == .failed(failure))
        #expect(!failure.isFinal == retries)
    }

    @Test func aTeamMachineRefusesTheStartWithNoRetry() async {
        let machine = Machine()
        machine.startReply = .refused(.sharedMachine)
        let model = machine.model()
        await model.start()
        #expect(machine.steps == [.start])
        #expect(model.state == .failed(.sharedMachine))
        #expect(AgentSignInFailure.sharedMachine.isFinal)
    }

    @Test func cancelStopsTheSignInOnTheMachine() async {
        let machine = Machine()
        let card = CodexSignInModel(state: .offer, run: { step in
            machine.steps.append(step)
            if case .start = step { return .code(CodexSignInGallery.sample) }
            if case .finish = step { try await Task.sleep(for: .seconds(60)) }
            return .notSignedIn
        }, copy: { _ in }, open: { _ in })
        let started = Task { await card.start() }
        while machine.steps.count < 2 { await Task.yield() }
        #expect(card.state == .code(CodexSignInGallery.sample, copied: true))
        await card.cancel()
        #expect(card.state == .offer)
        #expect(machine.steps.last == .cancel(loginID: "gallery-login"))
        started.cancel()
    }

    /// The machine's answers, as Rust sends them (cmux-tui `login_answer`, acpmux `agent_login`).
    @Test func repliesParseOnlyWhatTheMachineSent() {
        let code: JSONValue = .object(["loginId": .string("l1"), "userCode": .string("WXYZ-9876"),
                                       "url": .string("https://auth.openai.com/codex/device"), "needsCode": .bool(false)])
        #expect(AgentSignInReply.parse(.start, code)
            == .code(AgentSignInCode(loginID: "l1", userCode: "WXYZ-9876", url: URL(string: "https://auth.openai.com/codex/device")!)))
        // A page that is not https is never opened.
        let plain: JSONValue = .object(["loginId": .string("l1"), "userCode": .string("C"), "url": .string("http://x.test")])
        #expect(AgentSignInReply.parse(.start, plain) == .refused(.failed))
        let refused: JSONValue = .object(["refused": .object(["reason": .string("shared_machine")])])
        #expect(AgentSignInReply.parse(.start, refused) == .refused(.sharedMachine))
        #expect(AgentSignInReply.parse(.finish(loginID: "l1"), .object(["signedIn": .bool(true)])) == .signedIn)
        #expect(AgentSignInReply.parse(.finish(loginID: "l1"), .object(["signedIn": .bool(false)])) == .notSignedIn)
        #expect(AgentSignInFailure(reason: "something_new") == .failed)
    }

    /// A failed turn keeps the offer; a later good result of the same turn drops it.
    @Test func aFailedTurnOffersTheSignIn() throws {
        let store = AgentChatStore(source: PromptResendTests.Recorder())
        store.apply(.userMessage(text: "Fix it", promptId: "p", turnId: "t", attachments: [], at: Date()))
        store.apply(.turnSignIn(turnId: "t", offer: .codexDeviceCode))
        store.apply(.turnResult(turnId: "t", status: .failed, errorText: "Not signed in", at: Date()))
        #expect(try #require(store.turns.last).signIn == .codexDeviceCode)
        store.apply(.turnResult(turnId: "t", status: .completed, errorText: nil, at: Date()))
        #expect(try #require(store.turns.last).signIn == nil)
    }
}
