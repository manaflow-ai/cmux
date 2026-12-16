import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextControl
import Foundation
import Testing

/// Stands in for cmux's card: records each question and gives one answer.
final class ConsentCard: Sendable {
    let answer: ControlConsentAnswer
    private let asked = Mutex<[ControlConsentQuestion]>([])

    init(_ answer: ControlConsentAnswer) {
        self.answer = answer
    }

    var questions: [ControlConsentQuestion] { asked.withLock { $0 } }

    func ask(_ question: ControlConsentQuestion) async -> ControlConsentAnswer {
        asked.withLock { $0.append(question) }
        return answer
    }
}

/// The gate in front of the sensitive tier (ControlConsentGate): who passes, who gets cmux's card, and what the
/// person's answers do afterwards.
@MainActor
@Suite struct ControlConsentGateTests {
    static let catalog = RegistryControlBridge.catalog(from: ActionRegistry.standard())
    static let socket = ControlConnectionID(rawValue: 41)

    static let python = ControlCallerProgram(
        pid: 302, name: "python3", path: "/usr/bin/python3",
        signature: ControlCodeSignature(identifier: "com.apple.python3", teamID: nil, isApple: true, cdhash: "aa", path: "/usr/bin/python3"),
        insideCmux: false, isInterpreter: true, script: "/Users/p/sync.py")
    static let claude = ControlCallerProgram(
        pid: 202, name: "claude", path: "/Users/p/.local/bin/claude",
        signature: ControlCodeSignature(identifier: "com.anthropic.claude-code", teamID: "ANTHROPIC", developer: "Anthropic",
                                        cdhash: "bb", path: "/Users/p/.local/bin/claude"),
        insideCmux: true)
    static let unsigned = ControlCallerProgram(pid: 304, name: "tool", path: "/Users/p/bin/tool", signature: nil,
                                               signatureProblem: .unsigned, insideCmux: false)

    static let sendText = ControlRequest(id: "1", method: "action.run", params: ["action": "terminal.sendText", "args": ["text": "ls\n"]])
    static let token = ControlRequest(id: "2", method: "auth.token")
    static let ping = ControlRequest(id: "3", method: "system.ping")

    static func gate(_ caller: ControlRealCaller?, card: ConsentCard?, approvals: ControlProgramApprovals = .init(storage: .memory()),
                     declineMemory: Duration = .seconds(120), holdsNothing: Bool = false) -> ControlConsentGate {
        var ask: (@Sendable (ControlConsentQuestion) async -> ControlConsentAnswer)?
        if let card { ask = { await card.ask($0) } }
        return ControlConsentGate(caller: { _ in caller }, approvals: approvals, declineMemory: declineMemory, holdsNothing: holdsNothing,
                                  ask: ask)
    }

    static func refusal(_ gate: ControlConsentGate, _ request: ControlRequest,
                        connection: ControlConnectionID = socket) async -> ControlError? {
        await gate.refusal(for: request, connection: connection, catalog: catalog)
    }

    @Test func nothingFromInsideTheAppIsHeld() async {
        let card = ConsentCard(.declined)
        let gate = Self.gate(.program(Self.python), card: card)
        #expect(await Self.refusal(gate, Self.token, connection: .inProcess) == nil)
        #expect(await Self.refusal(gate, Self.ping) == nil)
        #expect(card.questions.isEmpty)
    }

    /// An agent in a cmux terminal runs commands, as before, without a card.
    @Test func anAgentInsideCmuxRunsTerminalCommandsSilently() async {
        let card = ConsentCard(.declined)
        #expect(await Self.refusal(Self.gate(.program(Self.claude), card: card), Self.sendText) == nil)
        #expect(card.questions.isEmpty)
    }

    /// The account token is asked of an agent inside cmux too, on the same card, naming it.
    @Test func anAgentInsideCmuxIsAskedForTheAccountToken() async throws {
        let card = ConsentCard(.allowed)
        let gate = Self.gate(.program(Self.claude), card: card)
        #expect(await Self.refusal(gate, Self.token) == nil)
        let question = try #require(card.questions.first)
        #expect(question.program.name == "claude" && question.program.insideCmux)
        #expect(question.use == .accountSignIn && question.request == "auth.token")
        #expect(question.originLine == ControlStrings.text("control.consent.fromTerminal", "It runs in a cmux terminal."))
        // Remembered for that program: no second card.
        #expect(await Self.refusal(gate, Self.token) == nil)
        #expect(card.questions.count == 1)
    }

    @Test func anOutsideProgramGetsTheCardAndOnceAllowedPassesLater() async throws {
        let card = ConsentCard(.allowed)
        let approvals = ControlProgramApprovals(storage: .memory())
        let gate = Self.gate(.program(Self.python), card: card, approvals: approvals)
        #expect(await Self.refusal(gate, Self.sendText) == nil)
        let question = try #require(card.questions.first)
        #expect(question.use == .terminalCommands && question.request == "terminal.sendText")
        #expect(question.identity.key == "apple.com.apple.python3")
        #expect(question.interpreterLine != nil)
        #expect(approvals.allows(question.identity, .terminalCommands))
        #expect(await Self.refusal(gate, Self.sendText) == nil)
        #expect(card.questions.count == 1)
        // Allowing one use allows only that one.
        #expect(await Self.refusal(gate, Self.token) == nil)
        #expect(card.questions.map(\.use) == [.terminalCommands, .accountSignIn])
    }

    @Test func aDeclinedProgramIsRefusedAndNotAskedAgainForAWhile() async {
        let card = ConsentCard(.declined)
        let gate = Self.gate(.program(Self.python), card: card)
        let first = await Self.refusal(gate, Self.sendText)
        #expect(first?.code == "consent.declined")
        #expect(first?.data?["program"] == .string("python3"))
        let again = await Self.refusal(gate, Self.sendText)
        #expect(again?.code == "consent.declined")
        #expect(card.questions.count == 1)
        // After the decline's memory it asks again.
        let forgetful = Self.gate(.program(Self.python), card: card, declineMemory: .zero)
        _ = await Self.refusal(forgetful, Self.sendText)
        _ = await Self.refusal(forgetful, Self.sendText)
        #expect(card.questions.count == 3)
    }

    @Test func anUnansweredQuestionIsRefusedAndAskedAgainNextTime() async {
        let card = ConsentCard(.timedOut)
        let gate = Self.gate(.program(Self.python), card: card)
        #expect(await Self.refusal(gate, Self.sendText)?.code == "consent.timed_out")
        #expect(await Self.refusal(gate, Self.sendText)?.code == "consent.timed_out")
        #expect(card.questions.count == 2)
    }

    @Test func aProgramWithNoSignatureIsRefusedWithoutACard() async {
        let card = ConsentCard(.allowed)
        let refusal = await Self.refusal(Self.gate(.program(Self.unsigned), card: card), Self.sendText)
        #expect(refusal?.code == "consent.unsigned")
        #expect(refusal?.data?["path"] == .string("/Users/p/bin/tool"))
        #expect(card.questions.isEmpty)
    }

    @Test func aRequestWithNoProgramBehindItIsRefused() async {
        let card = ConsentCard(.allowed)
        #expect(await Self.refusal(Self.gate(.unidentified, card: card), Self.sendText)?.code == "consent.no_program")
        #expect(await Self.refusal(Self.gate(nil, card: card), Self.sendText)?.code == "consent.no_program")
        // A terminal's own command is inside cmux: it runs commands, but has no program to ask about the token.
        #expect(await Self.refusal(Self.gate(.terminalCommand, card: card), Self.sendText) == nil)
        #expect(await Self.refusal(Self.gate(.terminalCommand, card: card), Self.token)?.code == "consent.no_program")
        #expect(card.questions.isEmpty)
    }

    @Test func cmuxsOwnCodeUsesEveryPartWithoutACard() async {
        let card = ConsentCard(.declined)
        let gate = Self.gate(.ownCode("optchat-chief"), card: card)
        #expect(await Self.refusal(gate, Self.token) == nil)
        #expect(await Self.refusal(gate, ControlRequest(id: "4", method: "action.run", params: ["action": "cloudDeliverSecrets"])) == nil)
        #expect(card.questions.isEmpty)
    }

    /// Before the app can show its card, what would need one is refused; inside callers still run commands.
    @Test func theStartingGateRefusesWhatNeedsAnAnswer() async {
        let outside = await Self.refusal(Self.gate(.program(Self.python), card: nil), Self.sendText)
        #expect(outside?.code == "unavailable")
        #expect(await Self.refusal(Self.gate(.program(Self.claude), card: nil), Self.sendText) == nil)
    }

    @Test func takingAnAnswerBackAsksAgain() async throws {
        let card = ConsentCard(.allowed)
        let approvals = ControlProgramApprovals(storage: .memory())
        let gate = Self.gate(.program(Self.python), card: card, approvals: approvals)
        _ = await Self.refusal(gate, Self.sendText)
        let key = try #require(approvals.all.first?.identity.key)
        #expect(approvals.revoke(key: key, use: .terminalCommands))
        #expect(approvals.all.isEmpty)
        _ = await Self.refusal(gate, Self.sendText)
        #expect(card.questions.count == 2)
        #expect(!approvals.revoke(key: "TEAM.unknown"))
    }

    @Test func approvalsSurviveARestartThroughTheirStorage() throws {
        let storage = ControlProgramApprovals.Storage.memory()
        let identity = try #require(Self.python.identity)
        ControlProgramApprovals(storage: storage).approve(identity, name: "python3", path: "/usr/bin/python3", use: .localFiles)
        let reread = ControlProgramApprovals(storage: storage)
        #expect(reread.allows(identity, .localFiles))
        #expect(!reread.allows(identity, .secrets))
        #expect(reread.all.first?.name == "python3")
    }

    @Test func aHeadlessTestLaunchHoldsNothing() async {
        let card = ConsentCard(.declined)
        #expect(await Self.refusal(Self.gate(.program(Self.python), card: card, holdsNothing: true), Self.token) == nil)
        #expect(card.questions.isEmpty)
        #if DEBUG
        #expect(ControlConsentGate.headlessTestLaunch(in: ["CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1"]))
        #endif
        #expect(!ControlConsentGate.headlessTestLaunch(in: ["CMUX_NEXT_SOCKET_MODE": "automation"]))
        #expect(!ControlConsentGate.headlessTestLaunch(in: ["CMUX_NEXT_NO_ACTIVATE": "1"]))
        #expect(!ControlConsentGate.headlessTestLaunch(in: [:]))
    }

    /// Cards that name who asks (a key, a macOS permission) show the program the kernel shows, never the name a
    /// socket request gives.
    @Test func askerNamesAreTheRealProgram() {
        let card = ConsentCard(.declined)
        #expect(Self.gate(.program(Self.claude), card: card).askerName(Self.socket, claimed: "Totally Safe Agent")
            == ControlStrings.format("control.caller.fromTerminal", "%@, from a cmux terminal", "claude"))
        #expect(Self.gate(.program(Self.python), card: card).askerName(Self.socket, claimed: "Totally Safe Agent") == "python3 sync.py")
        #expect(Self.gate(.ownCode("optchat-chief"), card: card).askerName(Self.socket, claimed: "Chief") == "Chief")
        #expect(Self.gate(.ownCode("optchat-chief"), card: card).askerName(Self.socket, claimed: nil) == "optchat-chief")
        #expect(Self.gate(.unidentified, card: card).askerName(Self.socket, claimed: "Totally Safe Agent") == nil)
        #expect(Self.gate(nil, card: card).askerName(Self.socket, claimed: "x") == nil)
        #expect(Self.gate(.program(Self.python), card: card).askerName(.inProcess, claimed: "Chief") == "Chief")
    }
}
