#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
import WebKit
@testable import CmuxMobileWorkspaces

/// A Mac's page that opens in this iPhone's own browser (Automatic for a public page, the default since 2026-12-17, or Always on iPhone)
/// and the Mac's sign-in for its site: the page asks while that Mac's choice is Ask, each answer's
/// result, Always Allow and Never Allow per Mac (not per site), the Mac's switch off, an older Mac,
/// and every way a waiting page moves on (a newer load, Mirror from Mac, the tab closing).
@MainActor @Suite(.serialized) struct MacSignInConsentTests {
    /// The Mac's side of `site-data`: what the phone asked, and the frame it answers.
    @MainActor final class FakeMac {
        var asked: [(tab: String, url: String, trigger: NativeBrowserTabs.SiteDataTrigger)] = []
        var frame: (String) -> Data? = { url in SiteDataFrames.signedIn(url) }
        var hands = true
        var hasSwitch = true
    }

    struct Rig {
        let native: NativeBrowserTabs
        let signIns: MacSignIns
        let mac: FakeMac
        let macID: String
    }

    func rig(choice: MacSignInTransfer? = nil, hands: Bool = true, hasSwitch: Bool = true) -> Rig {
        let name = "mac-sign-in-consent-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let signIns = MacSignIns(defaults: defaults)
        let macID = "mac-\(UUID().uuidString.prefix(8))"
        if let choice { signIns.setChoice(choice, for: macID) }
        let native = NativeBrowserTabs.unsaved(signIns: signIns)
        native.preference = { .phone }
        let mac = FakeMac()
        mac.hands = hands
        mac.hasSwitch = hasSwitch
        native.siteData = { [mac] _, tab, url, trigger in
            mac.asked.append((tab, url, trigger))
            return mac.frame(url)
        }
        native.macHandsSiteData = { [mac] _ in mac.hands }
        native.macHasSiteDataSwitch = { [mac] _ in mac.hasSwitch }
        native.macName = { _ in "Aziz's MacBook Pro" }
        native.listed(macID: macID, browserTabs: [])
        return Rig(native: native, signIns: signIns, mac: mac, macID: macID)
    }

    /// The Mac lists a new tab at `address`; the rule puts it on the phone; its page is built.
    func newTab(_ rig: Rig, _ tab: String, _ address: String = "https://signin.example/dashboard") throws -> BrowserTabModel {
        let placed = rig.native.listed(macID: rig.macID, browserTabs: [(id: tab, url: URL(string: address))])
        #expect(placed == [tab], "On iPhone puts the Mac's new page here")
        return try #require(rig.native.model(tab: tab, macID: rig.macID))
    }

    func until(_ check: () -> Bool) async {
        for _ in 0..<400 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func cookies(_ model: BrowserTabModel) async -> [String] {
        await model.webView.configuration.websiteDataStore.httpCookieStore.allCookies().map(\.name).sorted()
    }

    func cleanUp(_ rig: Rig) async {
        await rig.signIns.forget(macID: rig.macID)
    }

    // MARK: Ask

    @Test func askShowsTheAlertBeforeThePageLoads() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        let prompt = try #require(model.signInPrompt)
        #expect(prompt.site == "signin.example" && prompt.macID == rig.macID)
        #expect(model.isPreparing, "the page waits for the answer")
        #expect(model.url?.absoluteString == "https://signin.example/dashboard", "the address shows at once")
        #expect(rig.mac.asked.isEmpty, "nothing is asked of the Mac before the person answers")
        model.answerSignInPrompt(.dontAllow)
        await until { !model.isPreparing }
        await cleanUp(rig)
    }

    @Test func allowBringsTheSignInForThisPageOnly() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        model.answerSignInPrompt(.allow)
        await until { !model.isPreparing }
        #expect(model.signInPrompt == nil)
        #expect(rig.mac.asked.count == 1)
        #expect(rig.mac.asked.first?.tab == "t1")
        #expect(rig.mac.asked.first?.url == "https://signin.example/dashboard")
        #expect(rig.mac.asked.first?.trigger == .allowedOnIPhone)
        #expect(await cookies(model) == ["acme_session"], "only the page's site's cookie, in the Mac's store")
        #expect(rig.signIns.choice(for: rig.macID) == .ask, "Allow is this page only")

        // The Mac's next new page asks again.
        let next = try newTab(rig, "t2", "https://other.example/")
        await until { next.signInPrompt != nil }
        #expect(next.signInPrompt?.site == "other.example")
        next.answerSignInPrompt(.dontAllow)
        await until { !next.isPreparing }
        await cleanUp(rig)
    }

    @Test func alwaysAllowCoversEveryPageFromThatMac() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        model.answerSignInPrompt(.alwaysAllow)
        await until { !model.isPreparing }
        #expect(rig.signIns.choice(for: rig.macID) == .always)
        #expect(rig.mac.asked.count == 1)

        // Another site from the same Mac: no alert, its sign-in comes.
        let next = try newTab(rig, "t2", "https://other.example/home")
        await until { !next.isPreparing }
        #expect(next.signInPrompt == nil)
        #expect(rig.mac.asked.count == 2 && rig.mac.asked.last?.url == "https://other.example/home")

        // Another Mac still asks: the choice is per Mac.
        #expect(rig.signIns.choice(for: "another-mac") == .ask)
        await cleanUp(rig)
    }

    @Test func dontAllowLoadsSignedOutAndBecomesNeverForThatMac() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        model.answerSignInPrompt(.dontAllow)
        await until { !model.isPreparing }
        #expect(rig.mac.asked.isEmpty, "nothing comes from the Mac")
        #expect(rig.signIns.choice(for: rig.macID) == .never)
        #expect(model.url?.absoluteString == "https://signin.example/dashboard", "the page loads signed out, here")
        #expect(model.signInNotice == nil, "no line: the person chose")
        #expect(rig.native.isNative(tab: "t1", macID: rig.macID), "no fall back to the Mac's stream")
        #expect(await cookies(model).isEmpty)

        let next = try newTab(rig, "t2", "https://other.example/")
        #expect(!next.isPreparing && next.signInPrompt == nil, "Never Allow: no alert for the Mac's later pages")
        #expect(rig.mac.asked.isEmpty)
        await cleanUp(rig)
    }

    // MARK: The Mac's choice set in Settings

    @Test func alwaysNeverAsksAndBringsTheSignIn() async throws {
        let rig = rig(choice: .always)
        let model = try newTab(rig, "t1")
        await until { !model.isPreparing }
        #expect(model.signInPrompt == nil)
        #expect(rig.mac.asked.count == 1)
        #expect(await cookies(model) == ["acme_session"])
        await cleanUp(rig)
    }

    @Test func neverNeitherAsksNorBringsAnything() async throws {
        let rig = rig(choice: .never)
        let model = try newTab(rig, "t1")
        #expect(!model.isPreparing && model.signInPrompt == nil)
        #expect(model.signInNotice == nil)
        #expect(rig.mac.asked.isEmpty)
        await cleanUp(rig)
    }

    @Test func aChoiceMadeElsewhereAnswersEveryWaitingPageOfThatMac() async throws {
        let rig = rig()
        let first = try newTab(rig, "t1")
        let second = try newTab(rig, "t2", "https://other.example/")
        await until { first.signInPrompt != nil && second.signInPrompt != nil }
        // The person answered Always Allow on the first page: the one beside it goes on too.
        first.answerSignInPrompt(.alwaysAllow)
        await until { !first.isPreparing && !second.isPreparing }
        #expect(second.signInPrompt == nil)
        #expect(Set(rig.mac.asked.map(\.tab)) == ["t1", "t2"])
        await cleanUp(rig)
    }

    @Test func neverInSettingsLetsAWaitingPageLoadSignedOut() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        await rig.signIns.setChoice(.never, for: rig.macID)?.value
        await until { !model.isPreparing }
        #expect(model.signInPrompt == nil)
        #expect(rig.mac.asked.isEmpty)
        await cleanUp(rig)
    }

    // MARK: Sites the page goes to later

    /// A link to another signed-in site, or a sign-in's hop through its provider: only the first page brought its
    /// sign-in, so the next site opened signed out though the Mac's choice is Always Allow.
    @Test func alwaysBringsTheSignInOfASiteThePageGoesToLaterOnce() async throws {
        let rig = rig(choice: .always)
        let model = try newTab(rig, "t1")
        await until { !model.isPreparing }
        let next = try #require(URL(string: "https://provider.example/authorize"))
        let bring = try #require(model.bringSignIn?(next))
        await bring()
        #expect(rig.mac.asked.map(\.url) == ["https://signin.example/dashboard", "https://provider.example/authorize"])
        #expect(await cookies(model) == ["acme_session", "acme_session"])
        #expect(model.bringSignIn?(next) == nil, "asked once")
        #expect(model.bringSignIn?(try #require(URL(string: "https://signin.example/again"))) == nil, "the first page's site is settled")
        await cleanUp(rig)
    }

    @Test func aSiteThisIPhoneAlreadyHoldsCookiesOfIsLeftAlone() async throws {
        let rig = rig(choice: .always)
        let model = try newTab(rig, "t1")
        await until { !model.isPreparing }
        let own = try #require(HTTPCookie(properties: [.name: "mine", .value: "v", .domain: ".provider.example", .path: "/"]))
        await model.webView.configuration.websiteDataStore.httpCookieStore.setCookie(own)
        await model.bringSignIn?(try #require(URL(string: "https://login.provider.example/")))?()
        #expect(rig.mac.asked.count == 1, "the person signed in here themselves: nothing of the Mac's comes over it")
        await cleanUp(rig)
    }

    @Test func laterSitesNeedAlwaysAllow() async throws {
        let next = try #require(URL(string: "https://provider.example/"))
        let asking = rig()
        let model = try newTab(asking, "t1")
        await until { model.signInPrompt != nil }
        model.answerSignInPrompt(.allow)
        await until { !model.isPreparing }
        #expect(model.bringSignIn?(next) == nil, "Allow is the first page only")
        await cleanUp(asking)
        let never = rig(choice: .never)
        #expect(try newTab(never, "t1").bringSignIn?(next) == nil)
        await cleanUp(never)
    }

    @Test(.timeLimit(.minutes(1))) func aMacThatNeverAnswersDoesNotHoldThePage() async {
        let value = await FirstOf<Data>.value(within: .milliseconds(20)) {
            await withCheckedContinuation { (never: CheckedContinuation<Void, Never>) in
                Task { try? await Task.sleep(for: .seconds(2)); never.resume() }
            }
            return Data()
        }
        #expect(value == nil)
        #expect(await FirstOf<Int>.value(within: .seconds(30)) { 7 } == 7)
    }

    // MARK: Macs that don't hand over

    @Test func aMacWithItsSwitchOffSaysSoOnce() async throws {
        let rig = rig(hands: false, hasSwitch: true)
        let model = try newTab(rig, "t1")
        #expect(!model.isPreparing && model.signInPrompt == nil, "no alert: the Mac would refuse")
        #expect(model.signInNotice == NativeBrowserTabs.switchOffNotice(macName: "Aziz's MacBook Pro"))
        #expect(model.signInNotice?.contains("Share Cookies and Site Data on iPhone") == true)
        let next = try newTab(rig, "t2", "https://other.example/")
        #expect(next.signInNotice == nil, "once per Mac")
        #expect(rig.mac.asked.isEmpty)
        #expect(rig.native.isNative(tab: "t1", macID: rig.macID), "the page stays here, signed out")
        await cleanUp(rig)
    }

    @Test func aMacWithItsSwitchOffAndNeverSaysNothing() async throws {
        let rig = rig(choice: .never, hands: false, hasSwitch: true)
        let model = try newTab(rig, "t1")
        #expect(model.signInNotice == nil)
        await cleanUp(rig)
    }

    @Test func anOlderMacNeitherAsksNorSaysAnything() async throws {
        let rig = rig(hands: false, hasSwitch: false)
        let model = try newTab(rig, "t1")
        #expect(!model.isPreparing && model.signInPrompt == nil && model.signInNotice == nil)
        #expect(rig.mac.asked.isEmpty)
        await cleanUp(rig)
    }

    @Test func aMacWithOnlyTheHandOffIsAskedOnlyOnOpenOnIPhone() async throws {
        // An 11-24 hostd: `site-data-handoff-v1` without `site-data-switch-v1` refuses
        // `allowed_on_iphone`, so a page the rule placed neither asks nor sends it.
        let rig = rig(choice: .always, hands: true, hasSwitch: false)
        let placed = try newTab(rig, "t1")
        #expect(!placed.isPreparing && placed.signInPrompt == nil && placed.signInNotice == nil)
        #expect(rig.mac.asked.isEmpty)
        // The person's Open on iPhone: every Mac with the hand-off reads `open_on_iphone`.
        _ = rig.native.close(tab: "t1", macID: rig.macID)
        let opened = rig.native.open(tab: "t1", macID: rig.macID, at: URL(string: "https://signin.example/dashboard"), trigger: .openOnIPhone)
        await until { !opened.isPreparing }
        #expect(rig.mac.asked.map(\.trigger) == [.openOnIPhone])
        await cleanUp(rig)
    }

    // MARK: What the Mac sends

    @Test func aRefusalOrNothingUsableLoadsSignedOut() async throws {
        let rig = rig(choice: .always)
        // Incognito on the Mac: hostd refuses (`forbidden`), nothing comes.
        rig.mac.frame = { _ in nil }
        let refused = try newTab(rig, "t1")
        await until { !refused.isPreparing }
        #expect(refused.url?.absoluteString == "https://signin.example/dashboard")
        #expect(await cookies(refused).isEmpty)
        // A frame for another site than the page's: nothing is set.
        rig.mac.frame = { _ in SiteDataFrames.signedIn("https://evil.example/") }
        let other = try newTab(rig, "t2")
        await until { !other.isPreparing }
        #expect(await cookies(other).isEmpty)
        #expect(rig.native.isNative(tab: "t2", macID: rig.macID), "no fall back to the stream")
        await cleanUp(rig)
    }

    @Test func pagesOtherThanWebPagesNeverAsk() throws {
        for (address, hands) in [("https://example.com/", true), ("http://localhost:3000/", true),
                                 ("file:///Users/me/report.html", false), ("about:blank", false), ("data:text/html,x", false)] {
            #expect(NativeBrowserTabs.handsOver(try #require(URL(string: address))) == hands, "\(address)")
        }
        #expect(NativeBrowserTabs.siteLabel(try #require(URL(string: "https://www.GitHub.com/x"))) == "github.com")
    }

    @Test func theAlertNamesTheMacAndTheSite() {
        // HIG Alerts: a title that is a question names the Mac, sentence case with its punctuation;
        // the message names the site and refers to the buttons by their exact titles.
        #expect(NativeBrowserPage.signInTitle(macName: "Studio") == "Use your sign-in from “Studio”?")
        let message = NativeBrowserPage.signInMessage(site: "github.com")
        #expect(message.hasPrefix("github.com opens signed in"))
        // T45: the cookies keep the Mac's expiry (no 24-hour cap), and the message says so.
        #expect(message.contains("until they expire") && !message.contains("24 hours"))
        #expect(message.contains("Always Allow") && message.contains("Don't Allow"))
    }

    // MARK: A waiting page moves on

    @Test func mirrorFromMacCancelsTheAlert() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        _ = rig.native.close(tab: "t1", macID: rig.macID)
        #expect(model.signInPrompt == nil && !model.isPreparing)
        // A late tap on the gone alert does nothing.
        model.answerSignInPrompt(.alwaysAllow)
        #expect(rig.signIns.choice(for: rig.macID) == .ask)
        #expect(rig.mac.asked.isEmpty)
        await cleanUp(rig)
    }

    @Test func aNewerLoadCancelsTheAlert() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        model.load(try #require(URL(string: "https://elsewhere.example/")))
        #expect(model.signInPrompt == nil && !model.isPreparing)
        #expect(model.url?.absoluteString == "https://elsewhere.example/")
        await cleanUp(rig)
    }

    @Test func theTabClosingCancelsTheAlert() async throws {
        let rig = rig()
        let model = try newTab(rig, "t1")
        await until { model.signInPrompt != nil }
        rig.native.drop(tab: "t1", macID: rig.macID)
        #expect(model.signInPrompt == nil && !model.isPreparing)
        await cleanUp(rig)
    }

    @Test func openOnIPhoneAgainBringsTheSignInAgainEvenAtTheSameAddress() async throws {
        let rig = rig(choice: .always)
        let model = try newTab(rig, "t1")
        await until { !model.isPreparing }
        #expect(rig.mac.asked.count == 1)
        _ = rig.native.close(tab: "t1", macID: rig.macID)
        let again = rig.native.open(tab: "t1", macID: rig.macID, at: URL(string: "https://signin.example/dashboard"), trigger: .openOnIPhone)
        #expect(again === model, "the same page, its history kept")
        await until { !again.isPreparing }
        #expect(rig.mac.asked.count == 2)
        #expect(rig.mac.asked.last?.trigger == .openOnIPhone, "the person's Open on iPhone")
        await cleanUp(rig)
    }

    @Test func aPageDecidedOnceNeverAsksAgainAfterARelaunch() async throws {
        let name = "mac-sign-in-relaunch-\(UUID().uuidString)"
        let saved = UserDefaults(suiteName: name)!
        saved.removePersistentDomain(forName: name)
        let signIns = MacSignIns(defaults: saved)
        // The tabs' own database, as the app's is, each change written at once.
        let tabs = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory).appending(path: "tabs.sqlite")
        let macID = "mac-relaunch-\(UUID().uuidString.prefix(8))"
        var asked = 0
        func make() -> NativeBrowserTabs {
            let native = NativeBrowserTabs(disk: .database(tabs), signIns: signIns)
            native.preference = { .phone }
            native.siteData = { _, _, url, _ in asked += 1; return SiteDataFrames.signedIn(url) }
            native.macHandsSiteData = { _ in true }
            native.macHasSiteDataSwitch = { _ in true }
            return native
        }
        let native = make()
        native.listed(macID: macID, browserTabs: [])
        native.listed(macID: macID, browserTabs: [(id: "t1", url: URL(string: "https://signin.example/"))])
        let model = try #require(native.model(tab: "t1", macID: macID))
        await until { model.signInPrompt != nil }
        model.answerSignInPrompt(.allow)
        await until { !model.isPreparing }
        #expect(asked == 1)

        let relaunched = make()
        let restored = try #require(relaunched.model(tab: "t1", macID: macID))
        #expect(!restored.isPreparing && restored.signInPrompt == nil, "the page opens where it was, no alert")
        #expect(asked == 1)
        await signIns.forget(macID: macID)
    }

    @Test func aPageNeverLoadedBeforeARelaunchStillAsks() async throws {
        let name = "mac-sign-in-unloaded-\(UUID().uuidString)"
        let saved = UserDefaults(suiteName: name)!
        saved.removePersistentDomain(forName: name)
        let signIns = MacSignIns(defaults: saved)
        // The tabs' own database, as the app's is, each change written at once.
        let tabs = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory).appending(path: "tabs.sqlite")
        let macID = "mac-unloaded-\(UUID().uuidString.prefix(8))"
        func make() -> NativeBrowserTabs {
            let native = NativeBrowserTabs(disk: .database(tabs), signIns: signIns)
            native.preference = { .phone }
            native.siteData = { _, _, url, _ in SiteDataFrames.signedIn(url) }
            native.macHandsSiteData = { _ in true }
            native.macHasSiteDataSwitch = { _ in true }
            return native
        }
        let native = make()
        native.listed(macID: macID, browserTabs: [])
        // Placed while the tab was off screen: no page was built before the app quit.
        native.listed(macID: macID, browserTabs: [(id: "t1", url: URL(string: "https://signin.example/"))])
        let relaunched = make()
        let model = try #require(relaunched.model(tab: "t1", macID: macID))
        await until { model.signInPrompt != nil }
        #expect(model.signInPrompt?.site == "signin.example")
        model.answerSignInPrompt(.dontAllow)
        await until { !model.isPreparing }
        await signIns.forget(macID: macID)
    }

    @Test func eachMacsPagesUseThatMacsOwnStore() async throws {
        let rig = rig(choice: .always)
        let model = try newTab(rig, "t1")
        await until { !model.isPreparing }
        #expect(model.webView.configuration.websiteDataStore.identifier == MacSignIns.storeIdentifier(rig.macID))
        #expect(rig.signIns.storedMacs.contains(rig.macID))
        await cleanUp(rig)
    }
}

/// A Mac's `site-data` frame for a page's site: one HttpOnly sign-in cookie (30 days on the Mac,
/// and here), a cookie of another site the phone must drop, and one storage item.
enum SiteDataFrames {
    static func signedIn(_ url: String) -> Data? {
        guard let host = URL(string: url)?.host() else { return nil }
        let expires = Int64(Date().timeIntervalSince1970 * 1000) + 30 * 86_400_000
        return Data("""
        {"v":1,"site":"\(host)","url":"\(url)","handed_at_ms":0,"cookies":[
          {"name":"acme_session","value":"v","domain":"\(host)","path":"/","expires_ms":\(expires),"secure":true,"http_only":true,"same_site":"lax"},
          {"name":"tracker","value":"x","domain":"ads.invalid","path":"/","secure":true,"http_only":false}],
         "local_storage":[{"origin":"https://\(host)","items":[["theme","dark"]]}]}
        """.utf8)
    }
}
#endif
