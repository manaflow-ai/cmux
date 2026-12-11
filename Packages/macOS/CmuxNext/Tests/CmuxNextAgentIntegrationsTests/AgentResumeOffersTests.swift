@testable import CmuxNextAgentIntegrations
import Foundation
import Testing

/// The offer to turn on an agent CLI's hooks: one toast per agent while it shows; Turn On runs the
/// install, Never records the agent, Not Now keeps nothing so the next start asks again.
@MainActor struct AgentResumeOffersTests {
    final class Log {
        var shown: [String] = []
        var answers: [(AgentResumeOffers.Answer) -> Void] = []
        var installs: [String] = []
        var nevers: [String] = []
        var reports: [AgentResumeOffers.Outcome] = []
    }

    static func offers(_ log: Log, installRefusal: String? = nil) -> AgentResumeOffers {
        AgentResumeOffers(
            install: { agent in log.installs.append(agent); return installRefusal },
            never: { log.nevers.append($0) },
            present: { offer, answer in log.shown.append(offer.agent); log.answers.append(answer) },
            report: { _, outcome in log.reports.append(outcome) })
    }

    static let agy = AgentResumeOffers.Offer(agent: "antigravity", name: "Antigravity")

    @Test func oneOfferPerAgentShowsAtATime() {
        let log = Log()
        let offers = Self.offers(log)
        offers.take(Self.agy)
        offers.take(Self.agy)  // a second agy tab while the first offer shows
        offers.take(.init(agent: "opencode", name: "OpenCode"))
        #expect(log.shown == ["antigravity", "opencode"])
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
            present: { offer, answer in log.shown.append(offer.agent); log.answers.append(answer) },
            report: { _, outcome in log.reports.append(outcome) })
        offers.take(Self.agy)
        #expect(await offers.answer(.turnOn, for: Self.agy) == .turnedOn)
        #expect(log.shown == ["antigravity"])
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
        #expect(log.shown == ["antigravity", "antigravity"])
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
