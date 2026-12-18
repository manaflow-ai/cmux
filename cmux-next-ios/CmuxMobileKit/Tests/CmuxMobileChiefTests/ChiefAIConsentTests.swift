#if os(iOS)
import CmuxMobileModel
import Foundation
import XCTest
@testable import CmuxMobileChief

/// App Review 5.1.2(i): Chief's AI question is asked once per installation of the app
/// (2026-12-17): one agreement covers every account, Mac and Chief, survives sign-out, relaunch
/// and update, and only a reinstall asks again.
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

    /// A fresh install has no answer: the first send asks.
    func testAFreshInstallAsks() {
        XCTAssertNil(defaults.object(forKey: ChiefAIConsent.key))
        XCTAssertFalse(ChiefAIConsent.isGranted, "nothing agreed on this install yet")
    }

    /// Agreed once: another Mac, another account, a sign-out and sign-in, a relaunch: never asked again.
    func testOneAgreementCoversEveryAccountAndMac() {
        let accounts = AccountPreferences(defaults: defaults)
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        accounts.activate(userID: "user-a")
        defaults.set("mac-1", forKey: "cmuxMobile.live.mac.team-a")
        XCTAssertFalse(ChiefAIConsent.isGranted)

        ChiefAIConsent.set(true)
        XCTAssertTrue(ChiefAIConsent.isGranted)

        defaults.set("mac-2", forKey: "cmuxMobile.live.mac.team-a")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "another Mac's Chief must not ask again")

        accounts.stash(userID: "user-a")
        store.resetForSignOut(defaults: defaults)
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "signing out keeps the install's answer")

        accounts.activate(userID: "user-b")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "another account on this install is not asked")
        accounts.stash(userID: "user-b")
        accounts.activate(userID: "user-a")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted, "signing in again is not asked")

        accounts.stash(userID: "user-a")
        accounts.forget(userID: "user-a")
        relaunch()
        XCTAssertTrue(ChiefAIConsent.isGranted)
        XCTAssertEqual(defaults.object(forKey: ChiefAIConsent.key) as? Bool, true)
    }

    /// The answer is a device setting, never one of an account's.
    func testTheAnswerIsNoAccountPreference() {
        XCTAssertFalse(AppStore.isAccountPreference(ChiefAIConsent.key))
        XCTAssertFalse(AccountPreferences.moves(ChiefAIConsent.key))
    }

    /// Builds that asked again per engine kept, beside the YES, the companies it named. Any YES counts.
    func testAYesFromTheAnswerPerEngineCoversEverything() {
        for listed in [["anthropic"], ["openai"], ["harness:cmux-models", "harness:claude"], ["unknown"]] {
            defaults.set(true, forKey: ChiefAIConsent.key)
            defaults.set(listed, forKey: "cmuxMobile.chief.aiSharingProviders")
            relaunch()
            XCTAssertTrue(ChiefAIConsent.isGranted, "agreed before for \(listed): not asked again")
        }
    }

    func testAgreeingHoldsOverALaunchArgumentThatSaidNo() {
        ChiefAIConsent.defaults = .standard
        defer { UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key) }
        UserDefaults.standard.removeObject(forKey: ChiefAIConsent.key)
        var arguments = savedArguments
        arguments[ChiefAIConsent.key] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        XCTAssertFalse(ChiefAIConsent.isGranted, "the launch argument asks before the first send")

        ChiefAIConsent.set(true)
        XCTAssertTrue(ChiefAIConsent.isGranted, "after Agree and Send, the send goes; it must not ask again")

        ChiefAIConsent.set(false)
        XCTAssertFalse(ChiefAIConsent.isGranted, "turning sharing off in Chief's info asks again")
    }
}
#endif
