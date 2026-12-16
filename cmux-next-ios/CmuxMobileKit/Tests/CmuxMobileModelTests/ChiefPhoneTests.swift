import CmuxMobileModel
import Foundation
import Testing

/// Settings → Chief → Phone Number (plans/cmux-next/chief-phone-call-DESIGN.md sections 3.1 and 5): the
/// wire shape, the page's states as one mapping, number text, failures, and the model's actions.
@Suite struct ChiefPhoneStatusTests {
    @Test func decodesTheServiceShape() throws {
        let json = """
        {"configured":true,"provider":"sim","state":"active","number":"+14155550142",
         "owner":{"number_masked":"+1 •••-•••-0187","verified":false},
         "verify":{"code":"482913","expires_at":"2026-12-15T10:10:00Z"},
         "mac":{"online":false,"reason":"sleep"},"voicemail":{"waiting":2},
         "recent":[{"id":"c1","at":"2026-12-15T09:00:00.120Z","kind":"answered","seconds":184},
                   {"id":"c2","at":"2026-12-15T08:00:00Z","kind":"forwarded","seconds":3}]}
        """
        let status = try JSONDecoder().decode(ChiefPhoneStatus.self, from: Data(json.utf8))
        #expect(status.configured && status.state == .active && status.number == "+14155550142")
        #expect(status.owner == ChiefPhoneStatus.Owner(numberMasked: "+1 •••-•••-0187", verified: false))
        #expect(status.verify?.code == "482913" && status.verify?.expiresDate != nil)
        #expect(status.mac == .init(online: false, reason: "sleep"))
        #expect(status.voicemail.waiting == 2)
        #expect(status.recent.map(\.kind) == [.answered, .missed], "an unknown kind reads as missed")
        #expect(status.recent[0].date != nil, "fractional seconds parse")
    }

    @Test func notConfiguredNeedsOnlyItsFlag() throws {
        let status = try JSONDecoder().decode(ChiefPhoneStatus.self, from: Data(#"{"configured":false}"#.utf8))
        #expect(!status.configured && status.state == .off && status.recent.isEmpty && !status.mac.online)
        #expect(ChiefPhoneScreen.make(status: status, problem: nil) == .notConfigured)
    }

    @Test func voicemailListDecodesMaskedCaller() throws {
        let json = #"[{"id":"v1","at":"2026-12-15T09:00:00Z","seconds":42,"from_masked":"+1 •••-•••-0187"}]"#
        let list = try JSONDecoder().decode([ChiefPhoneVoicemail].self, from: Data(json.utf8))
        #expect(list == [ChiefPhoneVoicemail(id: "v1", at: "2026-12-15T09:00:00Z", seconds: 42, fromMasked: "+1 •••-•••-0187")])
    }
}

@Suite struct ChiefPhoneScreenTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let number = "+14155550142"

    func status(_ state: ChiefPhoneStatus.State = .active, number: String? = "+14155550142",
                owner: ChiefPhoneStatus.Owner? = nil, verify: ChiefPhoneStatus.Verify? = nil,
                online: Bool = true, waiting: Int = 0, recent: [ChiefPhoneStatus.Call] = []) -> ChiefPhoneStatus {
        ChiefPhoneStatus(configured: true, provider: "sim", state: state, number: number, owner: owner, verify: verify,
                         mac: .init(online: online), voicemail: .init(waiting: waiting), recent: recent)
    }

    @Test func loadingThenFailed() {
        #expect(ChiefPhoneScreen.make(status: nil, problem: nil) == .loading)
        #expect(ChiefPhoneScreen.make(status: nil, problem: .offline) == .failed(.offline))
    }

    @Test func offAndProvisioning() {
        #expect(ChiefPhoneScreen.make(status: status(.off, number: nil), problem: nil, now: now) == .off)
        #expect(ChiefPhoneScreen.make(status: status(.provisioning, number: nil), problem: nil, now: now) == .provisioning)
        #expect(ChiefPhoneScreen.make(status: status(.active, number: ""), problem: nil, now: now) == .off)
    }

    @Test func activeWithoutOwnerAsksForTheNumber() {
        guard case .line(let line) = ChiefPhoneScreen.make(status: status(), problem: nil, now: now) else {
            Issue.record("expected a line")
            return
        }
        #expect(line.number == number && !line.paused && line.owner == .needsNumber && line.mac == .answers)
    }

    @Test func aLiveCodeShowsUntilItExpires() {
        let live = ChiefPhoneStatus.Verify(code: "482913", expiresAt: ChiefPhoneStatus.stamp(now.addingTimeInterval(300)))
        let pending = ChiefPhoneStatus.Owner(numberMasked: "+1 •••-•••-0187", verified: false)
        let screen = ChiefPhoneScreen.make(status: status(owner: pending, verify: live), problem: nil, now: now)
        guard case .line(let line) = screen, case .verifying(let code, let expires, let masked) = line.owner else {
            Issue.record("expected verifying, got \(screen)")
            return
        }
        #expect(code == "482913" && masked == "+1 •••-•••-0187" && expires == now.addingTimeInterval(300))

        let stale = ChiefPhoneStatus.Verify(code: "482913", expiresAt: ChiefPhoneStatus.stamp(now.addingTimeInterval(-1)))
        guard case .line(let expired) = ChiefPhoneScreen.make(status: status(owner: pending, verify: stale), problem: nil, now: now) else {
            Issue.record("expected a line")
            return
        }
        #expect(expired.owner == .needsNumber, "an expired code asks for the number again")
    }

    @Test func verifiedOwnerPausedOfflineVoicemail() {
        let owner = ChiefPhoneStatus.Owner(numberMasked: "+1 •••-•••-0187", verified: true)
        let older = ChiefPhoneStatus.Call(id: "a", at: ChiefPhoneStatus.stamp(now.addingTimeInterval(-3600)), kind: .answered, seconds: 60)
        let newer = ChiefPhoneStatus.Call(id: "b", at: ChiefPhoneStatus.stamp(now.addingTimeInterval(-60)), kind: .voicemail, seconds: 42)
        let screen = ChiefPhoneScreen.make(status: status(.paused, owner: owner, online: false, waiting: 2, recent: [older, newer]),
                                           problem: nil, now: now)
        guard case .line(let line) = screen else {
            Issue.record("expected a line")
            return
        }
        #expect(line.owner == .verified(masked: "+1 •••-•••-0187"))
        #expect(line.paused && line.mac == .offline && line.voicemailsWaiting == 2)
        #expect(line.recent.map(\.id) == ["b", "a"], "newest first")
    }

    @Test func rowOnlyOutsideDeveloperBuildsOnceOffered() {
        #expect(ChiefPhoneModel.offered(status: nil, developerBuild: true))
        #expect(!ChiefPhoneModel.offered(status: nil, developerBuild: false))
        #expect(!ChiefPhoneModel.offered(status: ChiefPhoneStatus(configured: false, state: .off), developerBuild: false))
        #expect(ChiefPhoneModel.offered(status: status(.off, number: nil), developerBuild: false))
    }
}

@Suite struct ChiefPhoneNumberTests {
    @Test func typedNumbersBecomeE164() {
        #expect(ChiefPhoneNumber.e164("(415) 555-0187") == "+14155550187")
        #expect(ChiefPhoneNumber.e164("1 415 555 0187") == "+14155550187")
        #expect(ChiefPhoneNumber.e164("+44 20 7946 0958") == "+442079460958")
        #expect(ChiefPhoneNumber.e164(" +1.415.555.0187 ") == "+14155550187")
        for bad in ["", "555-0187", "+0 123 4567 89", "+1 415 555 0187 +2", "call me", "415-555-01x7", "+1234567"] {
            #expect(ChiefPhoneNumber.e164(bad) == nil, "\(bad)")
        }
    }

    @Test func displayAndDial() {
        #expect(ChiefPhoneNumber.display("+14155550142") == "+1 (415) 555-0142")
        #expect(ChiefPhoneNumber.display("+442079460958") == "+442079460958")
        #expect(ChiefPhoneNumber.telURL("+14155550142")?.absoluteString == "tel:+14155550142")
    }
}

@Suite struct ChiefPhoneProblemTests {
    @Test func serviceAnswersMapToThePagesWords() {
        #expect(ChiefPhoneProblem.from(status: 409, code: "chief_phone.has_number", message: "") == .hasNumber)
        #expect(ChiefPhoneProblem.from(status: 503, code: "chief_phone.not_configured", message: "") == .notConfigured)
        #expect(ChiefPhoneProblem.from(status: 429, code: "rate_limited", message: "") == .rateLimited)
        #expect(ChiefPhoneProblem.from(status: 400, code: "chief_phone.invalid_number", message: "") == .invalidNumber)
        #expect(ChiefPhoneProblem.from(status: 404, code: "http_404", message: "Not Found") == .unavailable)
        #expect(ChiefPhoneProblem.from(status: 502, code: "http_502", message: "") == .unavailable)
        #expect(ChiefPhoneProblem.from(status: 400, code: "bad", message: "That number can't take calls.") == .message("That number can't take calls."))
        #expect(ChiefPhoneProblem.from(status: 400, code: "bad", message: "{\"x\":1}") == .unavailable)
        #expect(ChiefPhoneProblem.from(urlError: .notConnectedToInternet) == .offline)
        #expect(ChiefPhoneProblem.from(urlError: .timedOut) == .unavailable)
    }
}

/// The model over a fake service: each action calls the route the design names and reads the state again.
@MainActor @Suite struct ChiefPhoneModelTests {
    @MainActor final class FakeService: ChiefPhoneService {
        var current = ChiefPhoneStatus(configured: true, provider: "sim", state: .off, mac: .init(online: true))
        var calls: [String] = []
        var failNext: ChiefPhoneProblem?

        private func check(_ name: String) throws {
            calls.append(name)
            if let failure = failNext {
                failNext = nil
                throw failure
            }
        }

        func status() async throws -> ChiefPhoneStatus { try check("GET"); return current }
        func getNumber(areaCode: String?) async throws -> ChiefPhoneStatus {
            try check("POST number")
            current.state = .active
            current.number = "+14155550142"
            return current
        }
        func releaseNumber() async throws {
            try check("DELETE number")
            current = ChiefPhoneStatus(configured: true, state: .off, mac: current.mac)
        }
        func setEnabled(_ enabled: Bool) async throws {
            try check("PUT \(enabled)")
            current.state = enabled ? .active : .paused
        }
        func startOwnerVerification(number: String) async throws -> ChiefPhoneStatus.Verify {
            try check("POST owner \(number)")
            let verify = ChiefPhoneStatus.Verify(code: "123456", expiresAt: ChiefPhoneStatus.stamp(Date().addingTimeInterval(600)))
            current.owner = .init(numberMasked: "•••0187", verified: false)
            current.verify = verify
            return verify
        }
        func removeOwner() async throws {
            try check("DELETE owner")
            current.owner = nil
            current.verify = nil
        }
        func voicemails() async throws -> [ChiefPhoneVoicemail] { try check("GET voicemails"); return [] }
    }

    @Test func getNumberVerifyPauseRelease() async {
        let service = FakeService()
        let model = ChiefPhoneModel(service: service)
        #expect(model.screen == .loading)
        await model.load()
        #expect(model.screen == .off)

        await model.getNumber()
        guard case .line(let line) = model.screen else {
            Issue.record("expected a line")
            return
        }
        #expect(line.owner == .needsNumber)

        await model.verifyOwner(typed: "(415) 555-0187")
        guard case .line(let verifying) = model.screen, case .verifying(let code, _, _) = verifying.owner else {
            Issue.record("expected verifying")
            return
        }
        #expect(code == "123456")

        await model.setPaused(true)
        guard case .line(let paused) = model.screen else { return }
        #expect(paused.paused)
        await model.setPaused(false)

        await model.removeOwner()
        await model.release()
        #expect(model.screen == .off)
        #expect(service.calls == ["GET", "POST number", "POST owner +14155550187", "GET", "PUT false", "GET", "PUT true", "GET",
                                  "DELETE owner", "GET", "DELETE number", "GET"])
        #expect(model.busy == nil && model.actionProblem == nil)
    }

    @Test func anUnreadableOwnerNumberNeverReachesTheService() async {
        let service = FakeService()
        let model = ChiefPhoneModel(service: service)
        await model.verifyOwner(typed: "555")
        #expect(model.actionProblem == ChiefPhoneModel.ActionProblem(action: .verify, problem: .invalidNumber))
        #expect(service.calls.isEmpty)
    }

    @Test func aFailedActionKeepsTheStateAndSaysWhy() async {
        let service = FakeService()
        let model = ChiefPhoneModel(service: service)
        await model.load()
        service.failNext = .rateLimited
        await model.getNumber()
        #expect(model.screen == .off)
        #expect(model.actionProblem == ChiefPhoneModel.ActionProblem(action: .getNumber, problem: .rateLimited))
    }

    @Test func aFailedRefreshKeepsTheLastAnswer() async {
        let service = FakeService()
        let model = ChiefPhoneModel(service: service)
        service.failNext = .offline
        await model.load()
        #expect(model.screen == .failed(.offline))
        await model.load()
        #expect(model.screen == .off)
        service.failNext = .unavailable
        await model.load()
        #expect(model.screen == .off, "a later failure keeps what was shown")
    }
}
