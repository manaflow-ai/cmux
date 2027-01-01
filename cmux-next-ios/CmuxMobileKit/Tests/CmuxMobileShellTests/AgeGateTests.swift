#if os(iOS)
import CmuxMobileModel
import DeclaredAgeRange
import Foundation
import Testing
@testable import CmuxMobileShell

/// The age range policy (docs/AGE-RANGE.md): who is asked, what each answer does, and what is kept.
@MainActor @Suite struct AgeGateTests {
    /// iOS's side, counted.
    @MainActor final class Phone {
        var eligible: Result<Bool, any Error> = .success(true)
        var answer: Result<AgeGate.Answer, any Error> = .success(.declined)
        private(set) var gates: [Int] = []

        var system: AgeGate.System {
            AgeGate.System(isEligible: { try self.eligible.get() }, request: { gate in
                self.gates.append(gate)
                return try self.answer.get()
            })
        }

        func share(_ lower: Int?, _ upper: Int?) { answer = .success(.shared(lowerBound: lower, upperBound: upper)) }
    }

    struct Offline: Error {}

    func url() -> URL { FileManager.default.temporaryDirectory.appending(path: "age-\(UUID().uuidString)/age-gate.json") }

    func gate(_ phone: Phone, _ url: URL?, os: String = "27.3", now: Date = Date()) -> AgeGate {
        AgeGate(system: phone.system, store: AgeGateStore(url: url), osVersion: os, now: { now })
    }

    @Test(arguments: [
        // California's ranges, then the app's own gate, then other laws' bounds.
        (nil, 13, AgeSignal.minor), (13, 16, .minor), (16, 18, .minor), (18, nil, .adult),
        (nil, 18, .minor), (16, 17, .minor), (21, nil, .adult),
        // Nothing known, or a range that spans 18: never an adult.
        (nil, nil, .unknown), (13, nil, .unknown), (16, 21, .unknown), (nil, 21, .unknown),
    ] as [(Int?, Int?, AgeSignal)])
    func boundsToSignal(lower: Int?, upper: Int?, signal: AgeSignal) {
        #expect(AgeSignal(lowerBound: lower, upperBound: upper) == signal)
    }

    @Test func noLawMeansNoRequest() async {
        let phone = Phone()
        phone.eligible = .success(false)
        phone.share(nil, 13)
        let gate = gate(phone, nil)
        await gate.check()
        #expect(phone.gates.isEmpty && !gate.isBlocked)
    }

    @Test func aFailedEligibilityCheckAsksNothingAndTriesAgain() async {
        let phone = Phone()
        phone.eligible = .failure(Offline())
        phone.share(nil, 13)
        let gate = gate(phone, nil)
        await gate.check()
        #expect(phone.gates.isEmpty && !gate.isBlocked)
        phone.eligible = .success(true)
        await gate.check()
        #expect(phone.gates == [18] && gate.isBlocked)
    }

    @Test(arguments: [(nil, 13), (13, 16), (16, 18)] as [(Int?, Int?)])
    func everyMinorRangeClosesTheApp(lower: Int?, upper: Int?) async {
        let phone = Phone()
        phone.share(lower, upper)
        let gate = gate(phone, nil)
        await gate.check()
        #expect(gate.isBlocked)
    }

    @Test(arguments: [.shared(lowerBound: 18, upperBound: nil), .shared(lowerBound: nil, upperBound: nil), .declined] as [AgeGate.Answer])
    func adultsAndUnknownsUseTheAppAndAreAskedOnce(answer: AgeGate.Answer) async {
        let phone = Phone()
        phone.answer = .success(answer)
        let gate = gate(phone, nil)
        await gate.check()
        await gate.check()
        #expect(!gate.isBlocked && phone.gates == [18])
    }

    @Test func anErrorIsNoAnswerSoTheNextCheckAsks() async {
        let phone = Phone()
        phone.answer = .failure(Offline())
        let file = url()
        let gate = gate(phone, file)
        await gate.check()
        #expect(!gate.isBlocked && AgeGateStore(url: file).record == nil)
        await gate.check()
        #expect(phone.gates.count == 2)
    }

    @Test func aClosedAppStaysClosedAfterARelaunchWithoutAsking() async {
        let phone = Phone(), file = url()
        phone.share(13, 16)
        await gate(phone, file).check()
        let relaunched = gate(phone, file)
        #expect(relaunched.isBlocked)
        await relaunched.check()
        #expect(phone.gates.count == 1)
    }

    @Test func onlyASharedAdultRangeOpensAClosedApp() async {
        let phone = Phone(), file = url()
        phone.share(16, 18)
        let gate = gate(phone, file)
        await gate.check()
        for answer in [.success(.declined), .success(.shared(lowerBound: nil, upperBound: nil)), .failure(Offline())] as [Result<AgeGate.Answer, any Error>] {
            phone.answer = answer
            await gate.checkAgain()
            #expect(gate.isBlocked && gate.stillBlocked)
        }
        phone.eligible = .success(false)
        phone.share(18, nil)
        await gate.checkAgain()
        #expect(gate.isBlocked, "no law here any more: not asked, still closed")
        phone.eligible = .success(true)
        await gate.checkAgain()
        #expect(!gate.isBlocked && !gate.stillBlocked)
        #expect(AgeGateStore(url: file).record?.blocked == false)
    }

    /// People who already had the app: the first launch of the update asks. Later it asks after 90 days, and at once
    /// after an iOS update.
    @Test func asksAgainAfterNinetyDaysOrAnIOSUpdate() async {
        let phone = Phone(), file = url(), start = Date(timeIntervalSince1970: 1_800_000_000)
        await gate(phone, file, now: start).check()
        #expect(phone.gates.count == 1)
        await gate(phone, file, now: start + AgeGate.askAgainAfter - 1).check()
        #expect(phone.gates.count == 1)
        await gate(phone, file, now: start + AgeGate.askAgainAfter).check()
        #expect(phone.gates.count == 2)
        await gate(phone, file, os: "27.4", now: start + AgeGate.askAgainAfter + 1).check()
        #expect(phone.gates.count == 3)
    }

    /// The file says when the app asked and whether it closed, never a range, and stays out of backups.
    @Test func theFileHoldsNoRangeAndIsNotBackedUp() async throws {
        let phone = Phone(), file = url()
        phone.share(13, 16)
        await gate(phone, file).check()
        let stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(stored.keys) == ["askedAt", "osVersion", "blocked"])
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func aRefusalIsNotAFailure() {
        guard #available(iOS 27.0, *) else { return }
        #expect(AgeRangeSystem.isRefusal(.notAvailable) && AgeRangeSystem.isRefusal(.declinedOnboarding))
        #expect(!AgeRangeSystem.isRefusal(.network) && !AgeRangeSystem.isRefusal(.invalidAccount) && !AgeRangeSystem.isRefusal(.invalidRequest))
    }

    /// The developer switch's stand-ins do what the real answers do, and store nothing.
    @Test func theDeveloperSwitchCoversEveryState() async {
        let closes: Set<String> = ["under-13", "13-15", "16-17"]
        for value in DevSwitch.ageSignal.options.map(\.value) where value != "system" {
            let gate = AgeGate(system: AgeRangeSystem.picked(value), store: AgeRangeSystem.pickedStore(value))
            await gate.check()
            #expect(gate.isBlocked == closes.contains(value), "\(value)")
            #expect(AgeRangeSystem.pickedStore(value).url == nil)
        }
    }
}
#endif
