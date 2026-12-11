import Foundation
import Testing
@testable import CmuxMobileModel
#if os(iOS)
import WebKit
#endif

/// Settings → Browser → Sign-ins from Macs: one choice per Mac (Aziz, 2026-12-04: per machine,
/// not per site), what each alert answer does to it, and what Never Allow, removing a Mac and
/// signing out take away.
@MainActor @Suite(.serialized) struct MacSignInsTests {
    func defaults() -> UserDefaults {
        let name = "mac-sign-ins-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aMacNeverChosenForAsks() {
        let signIns = MacSignIns(defaults: defaults())
        #expect(MacSignInTransfer.fallback == .ask)
        #expect(signIns.choice(for: "mac-a") == .ask)
        #expect(signIns.choices.isEmpty)
    }

    @Test func noMacNeverHandsAnythingOver() {
        let signIns = MacSignIns(defaults: defaults())
        #expect(signIns.choice(for: nil) == .never)
        #expect(signIns.choice(for: "") == .never)
        #expect(signIns.setChoice(.always, for: "") == nil)
        #expect(signIns.choices.isEmpty)
    }

    @Test func eachMacKeepsItsOwnChoiceAcrossLaunches() {
        let saved = defaults()
        let signIns = MacSignIns(defaults: saved)
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.never, for: "mac-b")
        #expect(signIns.choice(for: "mac-a") == .always)
        #expect(signIns.choice(for: "mac-b") == .never)
        #expect(signIns.choice(for: "mac-c") == .ask, "another Mac is not touched")

        let relaunched = MacSignIns(defaults: saved)
        #expect(relaunched.choice(for: "mac-a") == .always)
        #expect(relaunched.choice(for: "mac-b") == .never)
        #expect(relaunched.choice(for: "mac-c") == .ask)
    }

    @Test func askIsNotStoredAndAnUnknownValueAsks() {
        let saved = defaults()
        let signIns = MacSignIns(defaults: saved)
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.ask, for: "mac-a")
        #expect(saved.object(forKey: MacSignIns.choicesKey) == nil, "back to Ask leaves nothing saved")
        saved.set(["mac-a": "bogus", "mac-b": "always", "mac-c": "ask"], forKey: MacSignIns.choicesKey)
        let relaunched = MacSignIns(defaults: saved)
        #expect(relaunched.choice(for: "mac-a") == .ask)
        #expect(relaunched.choice(for: "mac-b") == .always)
        #expect(relaunched.choices == ["mac-b": .always])
    }

    @Test(arguments: [
        (MacSignInAnswer.allow, MacSignInTransfer.ask, true, MacSignInTransfer.ask),
        (.alwaysAllow, .ask, true, .always),
        (.dontAllow, .ask, false, .never),
    ])
    func eachAnswerSetsTheMacsChoice(_ answer: MacSignInAnswer, _ before: MacSignInTransfer,
                                     _ transfers: Bool, _ after: MacSignInTransfer) async {
        let signIns = MacSignIns(defaults: defaults())
        signIns.setChoice(before, for: "mac-a")
        let result = signIns.answer(answer, for: "mac-a")
        #expect(result.transfers == transfers)
        #expect(signIns.choice(for: "mac-a") == after)
        #expect((result.removal != nil) == (answer == .dontAllow), "only Don't Allow removes what the Mac brought")
        await result.removal?.value
        #expect(signIns.choice(for: "mac-b") == .ask, "an answer for one Mac leaves the others on Ask")
    }

    @Test func onlyNeverAllowStartsARemoval() async {
        let signIns = MacSignIns(defaults: defaults())
        #expect(signIns.setChoice(.always, for: "mac-a") == nil)
        #expect(signIns.setChoice(.ask, for: "mac-a") == nil)
        let removal = signIns.setChoice(.never, for: "mac-a")
        #expect(removal != nil)
        await removal?.value
    }

    @Test func listenersHearEachRealChange() {
        let signIns = MacSignIns(defaults: defaults())
        var heard: [String] = []
        signIns.onChoiceChanged { macID, choice in heard.append("\(macID)=\(choice.rawValue)") }
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.ask, for: "mac-b")
        _ = signIns.answer(.dontAllow, for: "mac-b")
        #expect(heard == ["mac-a=always", "mac-b=never"], "a choice set to what it was is not a change")
    }

    @Test func removingAMacForgetsItsChoice() async {
        let saved = defaults()
        let signIns = MacSignIns(defaults: saved)
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.never, for: "mac-b")
        await signIns.forget(macID: "mac-a")
        #expect(signIns.choice(for: "mac-a") == .ask)
        #expect(signIns.choice(for: "mac-b") == .never)
        #expect(MacSignIns(defaults: saved).choice(for: "mac-a") == .ask)
    }

    @Test func signingOutForgetsEveryMacsChoice() async {
        let saved = defaults()
        let signIns = MacSignIns(defaults: saved)
        signIns.setChoice(.always, for: "mac-a")
        signIns.setChoice(.never, for: "mac-b")
        await signIns.forgetAll()
        #expect(signIns.choices.isEmpty)
        #expect(saved.object(forKey: MacSignIns.choicesKey) == nil)
    }

    @Test func eachChoiceHasItsSettingsTitle() {
        #expect(MacSignInTransfer.allCases.map(\.title) == ["Ask", "Always Allow", "Never Allow"])
        #expect(MacSignInTransfer.allCases.allSatisfy { !$0.detail.isEmpty })
    }

    #if os(iOS)
    // MARK: Each Mac's own data store

    @Test func eachMacHasItsOwnStableStore() {
        let a = MacSignIns.storeIdentifier("mac-a")
        #expect(a == MacSignIns.storeIdentifier("mac-a"), "the same store after a relaunch")
        #expect(a != MacSignIns.storeIdentifier("mac-b"))
        #expect(a.uuidString.dropFirst(14).first == "5", "a version 5 layout")
        #expect(MacSignIns.storeIdentifier("") != a)
    }

    @Test func aMacsPagesAreRecordedSoTheyCanBeRemoved() async {
        let saved = defaults()
        let signIns = MacSignIns(defaults: saved)
        let store = signIns.dataStore(for: "mac-store-test-a")
        #expect(store.identifier == MacSignIns.storeIdentifier("mac-store-test-a"))
        #expect(signIns.storedMacs == ["mac-store-test-a"])
        #expect(MacSignIns(defaults: saved).storedMacs == ["mac-store-test-a"], "kept across launches")
        await signIns.removeData(for: "mac-store-test-a")
        #expect(signIns.storedMacs == ["mac-store-test-a"], "Remove Sign-ins empties the store, the Mac stays")
        await signIns.forget(macID: "mac-store-test-a")
        #expect(signIns.storedMacs.isEmpty, "a removed Mac's store goes")
    }

    @Test func neverAllowEmptiesThatMacsStoreOnly() async throws {
        let signIns = MacSignIns(defaults: defaults())
        let a = signIns.dataStore(for: "mac-never-a")
        let b = signIns.dataStore(for: "mac-never-b")
        let cookie = try #require(HTTPCookie(properties: [.name: "s", .value: "1", .domain: "example.com", .path: "/"]))
        await a.httpCookieStore.setCookie(cookie)
        await b.httpCookieStore.setCookie(cookie)
        await signIns.setChoice(.never, for: "mac-never-a")?.value
        #expect(await a.httpCookieStore.allCookies().isEmpty, "Never Allow removes what that Mac brought")
        #expect(await b.httpCookieStore.allCookies().count == 1, "another Mac's sign-ins stay")
        await signIns.forgetAll()
        #expect(await b.httpCookieStore.allCookies().isEmpty, "signing out removes every Mac's")
        #expect(signIns.storedMacs.isEmpty)
    }
    #endif
}
