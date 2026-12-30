import Foundation
import Testing
@testable import CmuxNextBrowserAutomation

/// `timeoutMs` comes from the driver call's params: any finite number passed `optionalNumber`, and
/// `Int64(_:)` of 1e30 traps.
@Suite struct DriverParamsTimeoutTests {
    private func timeout(_ value: Double) throws -> Duration? {
        try DriverParams(method: "page.goto", json: .object(["timeoutMs": .number(value)])).timeout()
    }

    @Test func aHugeTimeoutIsAFarDeadlineNotATrap() throws {
        for value in [1e30, 9.3e18, Double.greatestFiniteMagnitude] {
            let deadline = try #require(try timeout(value))
            #expect(deadline > .seconds(86_400))
        }
    }

    @Test func ordinaryTimeoutsKeepTheirMeaning() throws {
        #expect(try timeout(1_500) == .milliseconds(1_500))
        #expect(try timeout(0) == nil)
        #expect(try timeout(-5) == nil)
    }

    @Test @MainActor func cookieScopeAndMatchingDifferentialParity() throws {
        func refInScope(_ domain: String, host: String) -> Bool {
            let cookieDomain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !cookieDomain.isEmpty else { return false }
            return cookieDomain == host || host.hasSuffix("." + cookieDomain) || cookieDomain.hasSuffix("." + host)
        }
        let domains = ["", ".", "..", "example.com", ".example.com", "..EXAMPLE.COM..", "sub.example.com",
                       ".deep.sub.example.com", "notexample.com", "other.org", "caf\u{00E9}.example", ".CAF\u{00C9}.example"]
        let hosts = ["example.com", "sub.example.com", "a.b.example.com", "caf\u{00E9}.example", ""]
        for host in hosts {
            for dom in domains {
                #expect(WebKitDriver.inScope(dom, host: host) == refInScope(dom, host: host), "dom=\(dom) host=\(host)")
            }
        }

        func makeCookie(domain: String, path: String, secure: Bool) throws -> HTTPCookie {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: "sid", .value: "1", .domain: domain, .path: path,
            ]
            if secure { props[.secure] = "TRUE" }
            return try #require(HTTPCookie(properties: props))
        }
        let c1 = try makeCookie(domain: ".example.com", path: "/app", secure: true)
        let c2 = try makeCookie(domain: "example.com", path: "/app/", secure: false)
        #expect(WebKitDriver.cookie(c1, matches: try #require(URL(string: "https://sub.example.com/app"))))
        #expect(WebKitDriver.cookie(c1, matches: try #require(URL(string: "https://sub.example.com/app/v1"))))
        #expect(!WebKitDriver.cookie(c1, matches: try #require(URL(string: "https://sub.example.com/apple"))))
        #expect(!WebKitDriver.cookie(c1, matches: try #require(URL(string: "http://sub.example.com/app"))))
        #expect(WebKitDriver.cookie(c2, matches: try #require(URL(string: "http://example.com/app/item"))))
        #expect(!WebKitDriver.cookie(c2, matches: try #require(URL(string: "http://example.com/app"))))

        for (raw, expected) in [("Lax", HTTPCookieStringPolicy.sameSiteLax), ("STRICT", .sameSiteStrict), ("none", nil), ("", nil)] {
            let backed = BackedUpCookie(name: "k", value: "v", domain: "example.com", path: "/", expires: -1, httpOnly: false, secure: false, sameSite: raw)
            #expect(backed.httpCookie?.sameSitePolicy == expected)
        }
    }
}
