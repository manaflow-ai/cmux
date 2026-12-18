#if os(iOS)
import CmuxMobileModel
import Foundation
import XCTest
@testable import CmuxMobileChief

/// App Review 5.1.2(i): Chief's AI question names the company that gets what the person sends,
/// from the Mac's engine report, and "Agree and Send" agrees before the first send.
///
/// The question is asked once per installation of the app (2026-12-17). It used to be asked again
/// for every engine whose companies an earlier agreement had not named: another Mac whose Chief
/// ran Codex or Gemini, an endpoint the person added, or a Mac whose engine the phone had not read
/// yet. So it came up again and again. Now one agreement on the install covers every account, Mac,
/// Chief and engine, survives sign-out, relaunch and update, and only a reinstall asks again.
///
/// "Agree and Send" must also hold when a launch argument seeded the answer. The App Review gate
/// launches with `-cmuxMobile.chief.aiSharingConsent NO`; that value sits in UserDefaults'
/// argument domain, which shadows the YES the alert stores, so the send gate asked again after
/// every Agree and the draft never went (run 45334322455,
/// testChiefOpensAndAMessageSendsWithAReply: "the sent message must show; app alert: Chief Uses AI").
@MainActor
final class ChiefAIConsentTests: XCTestCase {
    private var savedArguments: [String: Any] = [:]
    private let suite = "ChiefAIConsentTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        ChiefAIConsent.defaults = defaults
        ChiefAIConsent.forgetAnswerForTesting()
    }

    override func tearDown() {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        ChiefAIConsent.defaults = .standard
        ChiefAIConsent.forgetAnswerForTesting()
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// A new launch: this process's answer is gone, UserDefaults decides.
    private func relaunch() { ChiefAIConsent.forgetAnswerForTesting() }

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

    // MARK: Asked once per installation

    /// A fresh install has no answer: the first send asks.
    func testAFreshInstallAsks() {
        XCTAssertNil(defaults.object(forKey: ChiefAIConsent.key))
        XCTAssertFalse(ChiefAIConsent.isGranted, "nothing agreed on this install yet")
    }

    /// Agreed once: another Mac (whose Chief runs another engine, or whose engine the phone has
    /// not read yet), another account, a sign-out and sign-in, a relaunch: never asked again.
    func testOneAgreementCoversEveryAccountMacAndEngine() {
        let accounts = AccountPreferences(defaults: defaults)
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        accounts.activate(userID: "user-a")
        defaults.set("mac-1", forKey: "cmuxMobile.live.mac.team-a")
        XCTAssertFalse(ChiefAIConsent.isGranted)

        ChiefAIConsent.agree()
        XCTAssertTrue(ChiefAIConsent.isGranted)

        // Another Mac: its Chief's engine names other companies, an endpoint, or nothing yet.
        defaults.set("mac-2", forKey: "cmuxMobile.live.mac.team-a")
        for engine in [providers("codex"), providers("gemini"), providers("cmux-models"), .unknown] {
            XCTAssertNotNil(ChiefAIConsent.message(for: engine))
            XCTAssertTrue(ChiefAIConsent.isGranted, "another Mac's Chief must not ask again")
        }

        // Sign out, as the app does: the account's preferences are put away and the live ones cleared.
        accounts.stash(userID: "user-a")
        store.resetForSignOut(defaults: defaults)
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "signing out keeps the install's answer")

        // Another account signs in, then the first one again.
        accounts.activate(userID: "user-b")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "another account on this install is not asked")
        accounts.stash(userID: "user-b")
        accounts.activate(userID: "user-a")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "signing in again is not asked")

        // An account deleted: its record goes, the install's answer stays.
        accounts.stash(userID: "user-a")
        accounts.forget(userID: "user-a")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted)
        XCTAssertEqual(defaults.object(forKey: ChiefAIConsent.key) as? Bool, true)
    }

    /// The answer is a device setting, never one of an account's: nothing that moves or clears
    /// an account's preferences touches it.
    func testTheAnswerIsNoAccountPreference() {
        XCTAssertFalse(AppStore.isAccountPreference(ChiefAIConsent.key))
        XCTAssertFalse(AccountPreferences.moves(ChiefAIConsent.key))
    }

    // MARK: Migration from the answer per engine

    /// Builds before this kept, beside the YES, the companies each agreement named, and asked
    /// again for any other. Any YES they stored counts now, whatever it listed.
    func testAYesFromTheAnswerPerEngineCoversEverything() {
        for listed in [["anthropic"], ["openai"], ["harness:cmux-models", "harness:claude"], ["unknown"]] {
            defaults.set(true, forKey: ChiefAIConsent.key)
            defaults.set(listed, forKey: ChiefAIConsent.legacyProvidersKey)
            relaunch()
            XCTAssertTrue(ChiefAIConsent.isGranted, "agreed before for \(listed): not asked again")
        }
        // The oldest YES, from the fixed question, listed nothing.
        defaults.removeObject(forKey: ChiefAIConsent.legacyProvidersKey)
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted)
    }

    /// The next answer drops the old list; it no longer means anything.
    func testTheNextAnswerDropsTheOldList() {
        defaults.set(true, forKey: ChiefAIConsent.key)
        defaults.set(["anthropic"], forKey: ChiefAIConsent.legacyProvidersKey)
        ChiefAIConsent.agree()
        XCTAssertNil(defaults.object(forKey: ChiefAIConsent.legacyProvidersKey))
    }

    /// A NO stored by the info page's switch stays a NO after the move.
    func testSharingTurnedOffBeforeStillAsks() {
        defaults.set(false, forKey: ChiefAIConsent.key)
        defaults.set([String](), forKey: ChiefAIConsent.legacyProvidersKey)
        relaunch()
        XCTAssertFalse(ChiefAIConsent.isGranted)
    }

    // MARK: Turning sharing off

    func testTurningSharingOffAsksAgainAndOnCoversEverything() {
        ChiefAIConsent.agree()
        ChiefAIConsent.withdraw()
        XCTAssertFalse(ChiefAIConsent.isGranted, "the person turned sharing off: the next send asks")
        relaunch()
        XCTAssertFalse(ChiefAIConsent.isGranted)

        ChiefAIConsent.agree()
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted)
    }

    func testAgreeingHoldsOverALaunchArgumentThatSaidNo() {
        ChiefAIConsent.defaults = .standard
        defer { UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key) }
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key)
        var arguments = savedArguments
        arguments[ChiefAIConsent.key] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        XCTAssertFalse(ChiefAIConsent.isGranted, "the launch argument asks before the first send")

        ChiefAIConsent.agree()
        XCTAssertTrue(ChiefAIConsent.isGranted, "after Agree and Send, the send goes; it must not ask again")

        ChiefAIConsent.withdraw()
        XCTAssertFalse(ChiefAIConsent.isGranted, "turning sharing off in Chief's info asks again")
    }
}
#endif
