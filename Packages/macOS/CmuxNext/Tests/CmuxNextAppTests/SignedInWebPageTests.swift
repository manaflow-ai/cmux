import CmuxNextBrowser
import Foundation
import Testing
import CmuxNextAccounts

/// Opening cmux's own site signed in (first-time user walkthrough 2026-12-01: the web asked a person who had
/// just signed in to the app to sign in again; nothing in the app called the web's session handoff).
@MainActor @Suite
struct SignedInWebPageTests {
    final class Calls {
        var runs: [Data] = []
        var writes: [([ChromiumCookieWrite], BrowserProfileID)] = []
        var namesAsked: [String] = []
    }

    static let cookies = #"{"kind":"cookies","after":"/dashboard/billing","cookies":[{"name":"hexclave-access","value":"v1","path":"/","secure":true,"httpOnly":false,"sameSite":"lax","expiresAt":1800086400},{"name":"__Host-hexclave-refresh-p1--default","value":"v2","path":"/","secure":true,"httpOnly":false,"sameSite":"lax","expiresAt":1802592000}]}"#

    func page(signedIn: Bool = true, answer: String = cookies, names: [String] = [], calls: Calls) -> SignedInWebPage {
        SignedInWebPage(
            web: URL(string: "https://cmux.com")!,
            signedIn: { signedIn },
            request: { url, names in
                .init(authWebOrigin: "https://cmux.com", url: url.absoluteString, signedIn: signedIn, stackProjectId: "p1",
                      bundleId: "com.cmuxterm.app.nightly", cookieNames: names, accessToken: "a", refreshToken: "r")
            },
            cookieNames: { _, host in calls.namesAsked.append(host); return names },
            run: { input in calls.runs.append(input); return Data((answer + "\n").utf8) },
            write: { writes, profile in calls.writes.append((writes, profile)) })
    }

    @Test func aSignedInAppWritesTheWebSessionIntoTheTabProfileBeforeThePageOpens() async throws {
        let calls = Calls()
        let wrote = await page(calls: calls).prepare(URL(string: "https://cmux.com/dashboard/billing")!, profile: .default)
        #expect(wrote)
        #expect(calls.namesAsked == ["cmux.com"])
        let sent = try JSONSerialization.jsonObject(with: try #require(calls.runs.first)) as? [String: Any]
        #expect(sent?["url"] as? String == "https://cmux.com/dashboard/billing")
        #expect(sent?["bundleId"] as? String == "com.cmuxterm.app.nightly")
        let (writes, profile) = try #require(calls.writes.first)
        #expect(profile == .default)
        #expect(writes.map(\.name) == ["hexclave-access", "__Host-hexclave-refresh-p1--default"])
        // Host-only cookies: no domain, the page's own URL.
        #expect(writes.allSatisfy { $0.domain.isEmpty && $0.url.absoluteString == "https://cmux.com/" && $0.secure && $0.sameSite == .lax })
        #expect(writes.first?.expires == Date(timeIntervalSince1970: 1_800_086_400))
    }

    @Test func otherSitesOrASignedOutAppNeverRunTheHandoff() async {
        let calls = Calls()
        for url in ["https://github.com/manaflow-ai/cmux", "https://cmux.com.evil.example/", "http://cmux.com/dashboard"] {
            #expect(await page(calls: calls).prepare(URL(string: url)!, profile: .default) == false)
        }
        #expect(await page(signedIn: false, calls: calls).prepare(URL(string: "https://cmux.com/dashboard")!, profile: .default) == false)
        #expect(calls.runs.isEmpty && calls.writes.isEmpty)
        #expect(page(calls: calls).mayHandOff(URL(string: "https://CMUX.com/pricing")!))
    }

    @Test func aPlainOrFailedAnswerOpensThePageAsItIs() async {
        for answer in [#"{"kind":"plain","reason":"alreadySignedIn"}"#, #"{"kind":"failed","step":"exchange","status":429}"#, "not json", ""] {
            let calls = Calls()
            #expect(await page(answer: answer, calls: calls).prepare(URL(string: "https://cmux.com/dashboard")!, profile: .default) == false)
            #expect(calls.runs.count == 1 && calls.writes.isEmpty)
        }
    }

    @Test func aDomainCookieKeepsItsDomain() {
        let cookie = SignedInWebPage.Cookie(name: "a", value: "b", domain: "cmux.com", path: "/", secure: true, httpOnly: true, sameSite: "none", expiresAt: nil)
        let write = SignedInWebPage.write(cookie, host: "cmux.com", scheme: "https")
        #expect(write?.domain == ".cmux.com")
        #expect(write?.sameSite == .noRestriction)
        #expect(write?.httpOnly == true && write?.expires == nil)
    }
}
