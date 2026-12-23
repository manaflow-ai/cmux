import Foundation
import Testing
@testable import CmuxNextPhone

/// iPhone Use's consent: the mode, saved and session approvals, the person's answers and Stop.
@MainActor @Suite struct IPhoneUseSessionTests {
    let sim = PhoneDeviceID(mode: .simulator, raw: "SIM-1")
    let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")
    let agent = IPhoneUseAgent(session: "chat:a", name: "Claude Code")

    @Test func rulesFollowTheModeAndSavedAnswers() {
        let none = IPhoneUseSavedApprovals()
        func decide(_ mode: IPhoneUseMode, _ id: PhoneDeviceID, _ access: IPhoneUseAccess = .act,
                    saved: IPhoneUseSavedApprovals = IPhoneUseSavedApprovals(), session: Set<String> = []) -> IPhoneUseDecision {
            IPhoneUseRules.fallbackDecide(mode: mode, phone: id, access: access, saved: saved, session: session)
        }
        #expect(decide(.approvedPhones, sim) == .allow, "simulators are approved")
        #expect(decide(.approvedPhones, phone) == .ask(remember: true))
        #expect(decide(.askEveryTime, sim) == .ask(remember: false))
        #expect(decide(.fullAccess, phone) == .allow)
        if case .deny(let code, _) = decide(.off, sim) { #expect(code == "iphone_use_off") } else { Issue.record("off allows") }
        #expect(decide(.off, sim, .discover) == .allow, "listing is always allowed")
        #expect(decide(.approvedPhones, phone, saved: IPhoneUseSavedApprovals(always: ["dev:DEV-1"])) == .allow)
        if case .deny(let code, _) = decide(.fullAccess, phone, saved: IPhoneUseSavedApprovals(never: ["dev:DEV-1"])) {
            #expect(code == "phone_never_allowed")
        } else { Issue.record("never allows") }
        #expect(decide(.askEveryTime, phone, saved: none, session: ["dev:DEV-1"]) == .allow)
        // The linked rules (Rust when it answers) agree with these on the simple cases.
        #expect(IPhoneUseRules.decide(mode: .approvedPhones, phone: sim, access: .act, saved: none, session: []) == .allow)
        #expect(IPhoneUseRules.decide(mode: .approvedPhones, phone: phone, access: .act, saved: none, session: []) == .ask(remember: true))
    }

    @Test func anAskWaitsForThePersonAndAllowForThisSessionSticks() async throws {
        let use = IPhoneUseSession(file: nil)
        var asked: [IPhoneUseQuestion] = []
        use.present = { question in
            asked.append(question)
            Task { @MainActor in use.answer(question.id, .session) }
        }
        try await use.authorize(phone, phoneName: "Aziz’s iPhone", agent: agent, access: .act)
        #expect(asked.count == 1)
        #expect(asked.first?.remember == true)
        try await use.authorize(phone, phoneName: "Aziz’s iPhone", agent: agent, access: .act)
        #expect(asked.count == 1, "the session's approval holds")
        // Another agent session is asked again.
        try await use.authorize(phone, phoneName: "Aziz’s iPhone", agent: IPhoneUseAgent(session: "chat:b"), access: .act)
        #expect(asked.count == 2)
        #expect(use.questions.isEmpty)
    }

    @Test func denyRefusesAndAlwaysIsSavedToTheFile() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "iphone-use-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let use = IPhoneUseSession(file: file)
        var next: IPhoneUseAnswer = .deny
        use.present = { question in Task { @MainActor in use.answer(question.id, next) } }
        await #expect(throws: PhoneError.iPhoneUseRefused) {
            try await use.authorize(phone, phoneName: "iPhone", agent: agent, access: .act)
        }
        next = .always
        try await use.authorize(phone, phoneName: "iPhone", agent: agent, access: .act)
        #expect(use.saved.always == ["dev:DEV-1"])
        await use.writing?.value
        let relaunched = IPhoneUseSession(file: file)
        await relaunched.loadSaved()
        #expect(relaunched.saved.always == ["dev:DEV-1"], "a relaunch keeps it")
        use.forget("dev:DEV-1")
        await use.writing?.value
        let again = IPhoneUseSession(file: file)
        await again.loadSaved()
        #expect(again.saved.isEmpty)
    }

    @Test func stopRefusesAgentActionsUntilAllowedAgainAndDeniesOpenQuestions() async throws {
        let use = IPhoneUseSession(file: nil)
        use.mode = { .fullAccess }
        use.noteAction(sim, phoneName: "iPhone 17", agent: agent, touch: PhonePoint(x: 3, y: 4))
        #expect(use.activity[sim]?.touchCount == 1)
        use.stop(sim)
        #expect(use.activity[sim] == nil)
        await #expect(throws: PhoneError.stoppedByPerson) {
            try await use.authorize(sim, phoneName: "iPhone 17", agent: agent, access: .act)
        }
        try await use.authorize(sim, phoneName: "iPhone 17", agent: agent, access: .look) // looking still works
        use.resume(sim)
        try await use.authorize(sim, phoneName: "iPhone 17", agent: agent, access: .act)

        use.mode = { .approvedPhones }
        let waiting = Task { @MainActor in try await use.authorize(phone, phoneName: "iPhone", agent: agent, access: .act) }
        while use.questions.isEmpty { await Task.yield() }
        use.stop(nil)
        await #expect(throws: (any Error).self) { try await waiting.value }
        #expect(use.questions.isEmpty)
        #expect(use.isStopped(PhoneDeviceID(mode: .simulator, raw: "OTHER")), "Stop with no phone stops every phone")
    }

    @Test func anAnswerToNoQuestionAnswersNothing() {
        #expect(!IPhoneUseSession(file: nil).answer("iphone-9", .always))
    }

    @Test func refusalsCarryTheCodesAgentsRead() async {
        let use = IPhoneUseSession(file: nil)
        use.mode = { .off }
        do {
            try await use.authorize(sim, phoneName: "Sim", agent: agent, access: .act)
            Issue.record("off must refuse")
        } catch let error as PhoneError {
            #expect(error.code == "iphone_use_off")
        } catch { Issue.record("\(error)") }
        #expect(PhoneError.iPhoneUseRefused.code == "approval_denied")
        #expect(PhoneError.stoppedByPerson.code == "approval_denied")
        #expect(PhoneError.outsideScreen.code == nil)
    }

    @Test func anUnansweredQuestionDeniesInTime() async {
        let use = IPhoneUseSession(file: nil)
        use.questionTimeout = .milliseconds(50)
        await #expect(throws: PhoneError.iPhoneUseRefused) {
            try await use.authorize(phone, phoneName: "iPhone", agent: agent, access: .act)
        }
        #expect(use.questions.isEmpty)
    }
}
