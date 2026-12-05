@testable import CmuxNextAgentIntegrations
import Foundation
import Testing

/// The offer to turn on an agent CLI's hooks: one question for every agent waiting (never a stack of
/// toasts of one kind); Turn On runs the installs, Never records the agents, Not Now keeps nothing so the
/// next start asks again.
@MainActor struct AgentResumeOffersTests {
    final class Log {
        var shown: [[String]] = []
        var answers: [(AgentResumeOffers.Answer) -> Void] = []
        var installs: [String] = []
        var nevers: [String] = []
        var reports: [AgentResumeOffers.Outcome] = []
        var reported: [[String]] = []
    }

    static func offers(_ log: Log, installRefusal: String? = nil) -> AgentResumeOffers {
        AgentResumeOffers(
            install: { agent in log.installs.append(agent); return installRefusal },
            never: { log.nevers.append($0) },
            present: { offers, answer in log.shown.append(offers.map(\.agent)); log.answers.append(answer) },
            report: { offers, outcome in log.reports.append(outcome); log.reported.append(offers.map(\.agent)) })
    }

    static let agy = AgentResumeOffers.Offer(agent: "antigravity", name: "Antigravity")

    static let opencode = AgentResumeOffers.Offer(agent: "opencode", name: "OpenCode")
    static let pi = AgentResumeOffers.Offer(agent: "pi", name: "Pi")

    @Test func offersWhileOneShowsJoinItsQuestion() {
        let log = Log()
        let offers = Self.offers(log)
        offers.take(Self.agy)
        offers.take(Self.agy)  // a second agy tab while the question shows
        offers.take(Self.opencode)
        // One question, asked again with both agents (the toast replaces itself), never a second toast.
        #expect(log.shown == [["antigravity"], ["antigravity", "opencode"]])
        #expect(offers.asking.map(\.agent) == ["antigravity", "opencode"])
    }

    @Test func oneAnswerAnswersEveryAgentAndTheReplacedQuestionCountsForNothing() async {
        let log = Log()
        let offers = Self.offers(log)
        offers.take(Self.opencode)
        offers.take(Self.pi)
        // The first question was replaced: its Not Now (its toast's dismissal) is ignored.
        log.answers[0](.notNow)
        #expect(offers.asking.map(\.agent) == ["opencode", "pi"])
        log.answers[1](.turnOn)
        #expect(offers.asking.isEmpty)
        #expect(offers.answering == ["opencode", "pi"])
        offers.take(Self.pi)  // pi starts again while its install runs: nothing asks
        #expect(log.shown.count == 2)
    }

    @Test func turnOnForSeveralReportsTheOnesOnAndTheOnesRefusedApart() async {
        let log = Log()
        let offers = AgentResumeOffers(
            install: { agent in log.installs.append(agent); return agent == "pi" ? "pi: a symlink is in the way" : nil },
            never: { log.nevers.append($0) },
            present: { offers, answer in log.shown.append(offers.map(\.agent)); log.answers.append(answer) },
            report: { offers, outcome in log.reports.append(outcome); log.reported.append(offers.map(\.agent)) })
        let outcome = await offers.answer(.turnOn, for: [Self.opencode, Self.pi, Self.agy])
        #expect(log.installs == ["opencode", "pi", "antigravity"])
        #expect(outcome == .failed("pi: a symlink is in the way"))
        #expect(log.reported == [["opencode", "antigravity"], ["pi"]])
        #expect(log.reports == [.turnedOn, .failed("pi: a symlink is in the way")])
    }

    @Test func neverForSeveralRecordsEveryAgent() async {
        let log = Log()
        let offers = Self.offers(log)
        #expect(await offers.answer(.never, for: [Self.opencode, Self.pi]) == .neverAgain)
        #expect(log.nevers == ["opencode", "pi"])
        #expect(log.installs.isEmpty)
    }

    @Test func turnOnRunsTheInstallAndSaysItIsOn() async {
        let log = Log()
        let offers = Self.offers(log)
        offers.take(Self.agy)
        #expect(await offers.answer(.turnOn, for: Self.agy) == .turnedOn)
        #expect(log.installs == ["antigravity"])
        #expect(log.nevers.isEmpty)
        #expect(log.reports == [.turnedOn])
        #expect(offers.showing.isEmpty)
    }

    @Test func aStartDuringTheInstallAsksNothing() async {
        let log = Log()
        var offers: AgentResumeOffers!
        offers = AgentResumeOffers(
            install: { agent in
                log.installs.append(agent)
                offers.take(Self.agy)  // agy starts again in another tab while the install runs
                return nil
            },
            never: { log.nevers.append($0) },
            present: { offers, answer in log.shown.append(offers.map(\.agent)); log.answers.append(answer) },
            report: { offers, outcome in log.reports.append(outcome); log.reported.append(offers.map(\.agent)) })
        offers.take(Self.agy)
        #expect(await offers.answer(.turnOn, for: Self.agy) == .turnedOn)
        #expect(log.shown == [["antigravity"]])
        #expect(offers.showing.isEmpty)
    }

    @Test func aRefusedInstallReportsTheCLIsWords() async {
        let log = Log()
        let offers = Self.offers(log, installRefusal: "a file cmux did not create is in the way")
        #expect(await offers.answer(.turnOn, for: Self.agy) == .failed("a file cmux did not create is in the way"))
        #expect(log.reports == [.failed("a file cmux did not create is in the way")])
    }

    @Test func neverRecordsTheAgentAndNotNowKeepsNothing() async {
        let log = Log()
        let offers = Self.offers(log)
        offers.take(Self.agy)
        #expect(await offers.answer(.notNow, for: Self.agy) == .later)
        #expect(log.nevers.isEmpty && log.installs.isEmpty && log.reports.isEmpty)
        // Not Now: the next start of agy asks again.
        offers.take(Self.agy)
        #expect(log.shown == [["antigravity"], ["antigravity"]])
        #expect(await offers.answer(.never, for: Self.agy) == .neverAgain)
        #expect(log.nevers == ["antigravity"])
        #expect(log.installs.isEmpty)
    }

    @Test func theNeverListAddsAnAgentOnce() {
        #expect(AgentResumeOffers.neverList(adding: "antigravity", to: []) == ["antigravity"])
        #expect(AgentResumeOffers.neverList(adding: "antigravity", to: ["kimi"]) == ["kimi", "antigravity"])
        #expect(AgentResumeOffers.neverList(adding: "kimi", to: ["kimi"]) == ["kimi"])
    }

    @Test func theDaemonEventNamesItsAgent() {
        #expect(AgentResumeOffers.offer(agent: "antigravity", name: "Antigravity") == Self.agy)
        #expect(AgentResumeOffers.offer(agent: "amp", name: nil) == .init(agent: "amp", name: "amp"))
        #expect(AgentResumeOffers.offer(agent: "amp", name: "") == .init(agent: "amp", name: "amp"))
        #expect(AgentResumeOffers.offer(agent: nil, name: "x") == nil)
        #expect(AgentResumeOffers.offer(agent: "", name: "x") == nil)
    }

    @Test func theInstallRunsTheCLIsAgentHookInstall() async {
        nonisolated final class Argv: @unchecked Sendable { var words: [String] = [] }
        let argv = Argv()
        let ok = await AgentResumeOffers.install("antigravity", cli: URL(fileURLWithPath: "/bin/cmux")) { _, arguments in
            argv.words = arguments
            return (0, Data("{}".utf8), Data())
        }
        #expect(ok == nil)
        #expect(argv.words == ["--json", "agent", "hook", "install", "antigravity"])
        let refused = await AgentResumeOffers.install("antigravity", cli: URL(fileURLWithPath: "/bin/cmux")) { _, _ in
            (1, Data(), Data(#"{"details":{"errors":["antigravity: a symlink is in the way"]}}"#.utf8))
        }
        #expect(refused == "a symlink is in the way")
        #expect(await AgentResumeOffers.install("antigravity", cli: nil) == "")
    }
}
