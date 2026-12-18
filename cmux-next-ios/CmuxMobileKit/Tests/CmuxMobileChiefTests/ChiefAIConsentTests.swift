#if os(iOS)
import Foundation
import XCTest
@testable import CmuxMobileChief

/// App Review 5.1.2(i): Chief's AI question names the company that gets what the person sends,
/// from the Mac's engine report, and "Agree and Send" covers only what it named.
///
/// The question used to name "Anthropic (Claude) and OpenAI" whatever engine Chief ran on, so a
/// Chief on Gemini or on an endpoint the person added (cmux models, a local model server) was
/// sent to a company the question never named. Each engine now names its own company, an engine
/// the phone cannot vouch for asks in general words, and a move to another company asks again.
///
/// "Agree and Send" must also hold when a launch argument seeded the answer. The App Review gate
/// launches with `-cmuxMobile.chief.aiSharingConsent NO`; that value sits in UserDefaults'
/// argument domain, which shadows the YES the alert stores, so the send gate asked again after
/// every Agree and the draft never went (run 45334322455,
/// testChiefOpensAndAMessageSendsWithAReply: "the sent message must show; app alert: Chief Uses AI").
final class ChiefAIConsentTests: XCTestCase {
    private var savedArguments: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key)
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.providersKey)
        ChiefAIConsent.forgetAnswerForTesting()
    }

    override func tearDown() {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key)
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.providersKey)
        ChiefAIConsent.forgetAnswerForTesting()
        super.tearDown()
    }

    /// The services of a Chief whose Mac reports `harness` (and the optional compactor and
    /// reaction-judge harnesses), as `chief.engine.get` answers.
    private func providers(_ harness: String?, compactor: String? = nil, classifier: String? = nil) -> ChiefAIProviders {
        ChiefAIProviders(ChiefEngineReport(engine: .init(harness: harness, compactorHarness: compactor,
                                                         classifierHarness: classifier)))
    }

    private let generic = "the AI service of the coding agent Chief uses on your Mac"
    private let companies = ["Anthropic", "OpenAI", "Google"]

    // MARK: The engine names its company

    func testClaudeNamesAnthropicOnly() {
        let claude = providers("claude")
        XCTAssertEqual(claude.named, [.anthropic])
        let message = ChiefAIConsent.message(for: claude)
        XCTAssertTrue(message.contains("Anthropic (Claude)"), message)
        XCTAssertFalse(message.contains("OpenAI"), "a Claude Chief sends nothing to OpenAI: \(message)")
        XCTAssertFalse(message.contains(generic), message)
    }

    /// A Codex Chief's turns go to OpenAI; its memory, pictures and reactions go through the
    /// compactor, which is Claude unless the owner picked another (optchat-chief `host.rs`).
    func testCodexNamesOpenAIAndTheClaudeCompactor() {
        let codex = providers("codex")
        XCTAssertEqual(codex.named, [.openai, .anthropic])
        let message = ChiefAIConsent.message(for: codex)
        XCTAssertTrue(message.contains("OpenAI (Codex)"), message)
        XCTAssertTrue(message.contains("Anthropic (Claude)"), message)

        XCTAssertEqual(providers("codex", compactor: "codex").named, [.openai],
                       "a Codex compactor: everything goes to OpenAI")
        XCTAssertEqual(providers("claude", classifier: "codex").named, [.anthropic, .openai],
                       "a Codex reaction judge adds OpenAI")
    }

    func testGeminiNamesGoogle() {
        let gemini = providers("gemini")
        XCTAssertEqual(gemini.named, [.google, .anthropic])
        XCTAssertTrue(ChiefAIConsent.message(for: gemini).contains("Google (Gemini)"))
    }

    /// An endpoint the person added (cmux models, a team route, a local server), another coding
    /// agent, or no report from the Mac yet: the phone cannot see where it sends, so it names no
    /// company rather than a wrong one.
    func testAnEngineThePhoneCannotNameAsksInGeneralWords() {
        let cases: [(String, ChiefAIProviders)] = [
            ("cmux models", providers("cmux-models")),
            ("a Claude gateway endpoint", providers("claude-gateway")),
            ("the team route", providers("claude-sr")),
            ("a local model server", providers("local-models")),
            ("OpenCode", providers("opencode")),
            ("no harness in the report", providers(nil)),
            ("an empty harness", providers("  ")),
            ("no report", ChiefAIProviders(nil)),
            ("a Codex Chief compacting on cmux models", providers("codex", compactor: "cmux-models")),
        ]
        for (label, unnamed) in cases {
            XCTAssertFalse(unnamed.isKnown, label)
            XCTAssertNil(unnamed.list, label)
            let message = ChiefAIConsent.message(for: unnamed)
            XCTAssertTrue(message.contains(generic), "\(label): \(message)")
            for company in companies {
                XCTAssertFalse(message.contains(company), "\(label) names \(company): \(message)")
            }
            let footer = ChiefAIConsent.footer(for: unnamed, report: "")
            XCTAssertTrue(footer.contains(generic), "\(label): \(footer)")
        }
    }

    func testTheFooterNamesTheSameCompanies() {
        let footer = ChiefAIConsent.footer(for: providers("codex"), report: "REPORT")
        XCTAssertTrue(footer.contains("OpenAI (Codex)") && footer.contains("Anthropic (Claude)"), footer)
        XCTAssertTrue(footer.hasSuffix("REPORT"), footer)
    }

    func testTheBrainsAnswerDecodes() throws {
        let json = #"{"engine": {"harness": "codex", "model": "gpt-5.5", "compactor_harness": null, "classifier_harness": "gemini"}}"#
        let report = try JSONDecoder().decode(ChiefEngineReport.self, from: Data(json.utf8))
        XCTAssertEqual(ChiefAIProviders(report).named, [.openai, .anthropic, .google])
    }

    // MARK: An agreement covers what it named

    func testAnotherCompanyAsksAgain() {
        ChiefAIConsent.agree(to: providers("claude"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("claude")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("codex")), "Codex sends to OpenAI, which Claude's question never named")

        ChiefAIConsent.agree(to: providers("codex"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("codex")))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("claude")), "agreeing to Codex keeps Claude's agreement")
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("gemini")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("cmux-models")))
    }

    /// The general question names no company, so its agreement covers no company: a cmux models
    /// Chief compacts on Claude too, yet a later Claude Chief must still ask, naming Anthropic.
    /// (Recording `anthropic` for it let a Claude Chief skip the question: ios-live run
    /// 20261205T085144Z-22505.)
    func testAnUnnamedEngineAsksForItself() {
        XCTAssertEqual(providers("cmux-models").keys, ["harness:cmux-models", "harness:claude"])
        ChiefAIConsent.agree(to: providers("cmux-models"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("cmux-models")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("local-models")), "another endpoint may send anywhere else")
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("claude")), "the general question named no company")
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("codex")), "the general question named no company")
    }

    /// A YES saved before the question named the engine's company: that question named
    /// Anthropic (Claude) and OpenAI, so it still covers a Claude or a Codex Chief, and only those.
    func testAYesFromTheFixedQuestionStillCoversClaudeAndCodex() {
        UserDefaults.standard.set(true, forKey: ChiefAIConsent.key)
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("claude")))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("codex")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("gemini")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("cmux-models")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: .unknown))

        ChiefAIConsent.agree(to: providers("gemini"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("codex")), "a new agreement keeps the old one")
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("gemini")))
    }

    func testTurningSharingOffEndsEveryAgreement() {
        ChiefAIConsent.agree(to: providers("codex"))
        ChiefAIConsent.withdraw()
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("claude")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("codex")))

        ChiefAIConsent.agree(to: providers("claude"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("claude")))
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("codex")), "turning it on again covers only what it names now")
    }

    func testAgreeingHoldsOverALaunchArgumentThatSaidNo() {
        var arguments = savedArguments
        arguments[ChiefAIConsent.key] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("claude")), "the launch argument asks before the first send")

        ChiefAIConsent.agree(to: providers("claude"))
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("claude")), "after Agree and Send, the send goes; it must not ask again")

        ChiefAIConsent.withdraw()
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("claude")), "turning sharing off in Chief's info asks again")
    }
    // MARK: Asked once per installation (red against the answer per engine)

    func testOnceForTheInstallAFreshInstallAsks() {
        XCTAssertFalse(ChiefAIConsent.isGranted(for: providers("claude")))
    }

    func testOnceForTheInstallCoversEveryMacAndEngine() {
        ChiefAIConsent.agree(to: providers("claude"))
        for (label, engine) in [("codex", providers("codex")), ("gemini", providers("gemini")),
                                ("cmux-models", providers("cmux-models")), ("unknown", ChiefAIProviders.unknown)] {
            ChiefAIConsent.forgetAnswerForTesting()
            XCTAssertTrue(ChiefAIConsent.isGranted(for: engine), "another Mac's Chief on \(label) must not ask again")
        }
    }

    func testOnceForTheInstallMigratesAYesForOneEngine() {
        UserDefaults.standard.set(true, forKey: ChiefAIConsent.key)
        UserDefaults.standard.set(["anthropic"], forKey: ChiefAIConsent.providersKey)
        XCTAssertTrue(ChiefAIConsent.isGranted(for: providers("codex")), "agreed before: not asked again")
        XCTAssertTrue(ChiefAIConsent.isGranted(for: .unknown), "agreed before: not asked again")
    }
}
#endif
