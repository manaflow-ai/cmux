@testable import CmuxNextBrowserTabs
import CmuxNextCompat
import Foundation
import Testing

/// The same-pane reuse rule of #17444 (#31894), in its package: which live browser tab of a pane
/// a page-requested tab reuses, and when that reuse loads the requested address.
struct BrowserTabMatchTests {
    private func tab(_ id: String, engine: String? = nil, profile: String = "default", _ shown: String?) -> BrowserTabMatch.Candidate {
        BrowserTabMatch.Candidate(id: id, engine: engine, profile: profile, shown: shown.flatMap(URL.init(string:)))
    }

    private func rule(_ url: String, engine: String = "webkit", profile: String? = nil) throws -> BrowserTabMatch {
        BrowserTabMatch(url: try #require(URL(string: url)), engine: engine, profile: profile)
    }

    @Test func theFirstTabShowingThePageInStripOrderMatches() throws {
        let tabs = [tab("a", "https://other.com/"), tab("b", "https://example.com/"), tab("c", "https://example.com/")]
        #expect(try rule("https://EXAMPLE.com/#section").first(in: tabs)?.id == "b")
    }

    @Test func anotherProfileOrEngineNeverMatches() throws {
        let tabs = [tab("a", profile: "work", "https://example.com/"), tab("b", engine: "cef", "https://example.com/")]
        #expect(try rule("https://example.com/").first(in: tabs) == nil)
        #expect(try rule("https://example.com/", profile: "work").first(in: tabs)?.id == "a")
        #expect(try rule("https://example.com/", engine: "cef").first(in: tabs)?.id == "b")
    }

    @Test func aRecordWithoutAnEngineIsWebKit() throws {
        #expect(try rule("https://example.com/").first(in: [tab("a", engine: "webkit", "https://example.com/")])?.id == "a")
        #expect(try rule("https://example.com/").first(in: [tab("a", "https://example.com/")])?.id == "a")
    }

    @Test func aTabWithNoPageOrAnotherPageNeverMatches() throws {
        let tabs = [tab("a", nil), tab("b", "https://example.com/other"), tab("c", "https://example.com/?q=1")]
        #expect(try rule("https://example.com/").first(in: tabs) == nil)
    }

    @Test func onlyAChangedFragmentNavigates() throws {
        let shown = tab("a", "https://example.com/#top")
        #expect(try rule("https://example.com/#section").navigates(shown))
        #expect(try rule("https://example.com/").navigates(shown))
        #expect(try !rule("https://example.com/#top").navigates(shown))
    }

    @Test func samePageIgnoresCaseOfSchemeAndHostATrailingSlashAndTheFragment() throws {
        func same(_ a: String, _ b: String) throws -> Bool {
            BrowserTabMatch.samePage(try #require(URL(string: a)), try #require(URL(string: b)))
        }
        #expect(try same("HTTPS://Example.COM/docs/", "https://example.com/docs#intro"))
        #expect(try same("https://example.com", "https://example.com/"))
        #expect(try !same("https://example.com/Docs", "https://example.com/docs"))
        #expect(try !same("https://example.com/a?x=1", "https://example.com/a?x=2"))
        #expect(try !same("http://example.com/", "https://example.com/"))
    }

    @Test func samePageDifferentialParityWithURLComponents() throws {
        func refSamePage(_ a: URL, _ b: URL) -> Bool {
            func key(_ url: URL) -> String? {
                guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
                parts.fragment = nil
                parts.scheme = parts.scheme?.lowercased()
                parts.host = parts.host?.lowercased()
                if parts.path.count > 1, parts.path.hasSuffix("/") { parts.path.removeLast() }
                if parts.path.isEmpty, parts.host != nil { parts.path = "/" }
                return parts.string
            }
            guard let left = key(a) else { return false }
            return left == key(b)
        }
        let samples: [URL] = [
            "https://example.com", "https://EXAMPLE.com/", "HTTPS://Example.COM/#frag",
            "https://example.com/a/b", "https://example.com/a/b/", "https://example.com/a/b//#x",
            "https://example.com///", "https://example.com//",
            "https://example.com?q=1", "https://example.com/?q=1#top",
            "https://example.com/a?q=1", "https://example.com/a/?q=1",
            "https://example.com/a?", "https://example.com/a",
            "https://example.com:443/path", "https://example.com:0443/path",
            "https://example.com:8080/path/", "https://example.com:/path",
            "https://user:pass@Example.COM/p/", "https://[::1]:8080/p/",
            "https://example.com/hello%20world/", "https://example.com/hello%20world",
            "https://example.com/a%2fb/", "https://example.com/a%2Fb",
            "https://example.com/caf%C3%A9/", "about:blank", "mailto:User@Example.COM",
            "file:///tmp/test/", "cmux://history?q=1",
        ].compactMap(URL.init(string:))
        let base = try #require(URL(string: "https://example.com/dir/"))
        let relative = try #require(URL(string: "page/", relativeTo: base))
        let all = samples + [relative]
        for a in all {
            for b in all {
                #expect(BrowserTabMatch.samePage(a, b) == refSamePage(a, b), "mismatch for \(a.absoluteString) vs \(b.absoluteString)")
            }
        }
        let candidates = all.enumerated().map { BrowserTabMatch.Candidate(id: "\($0.offset)", engine: "webkit", profile: "default", shown: $0.element) }
        for target in [samples[0], samples[15], samples[18], samples[20], relative] {
            let match = BrowserTabMatch(url: target, engine: "webkit", profile: nil)
            let expected = candidates.first { $0.shown.map { refSamePage($0, target) } == true }
            #expect(match.first(in: candidates)?.id == expected?.id)
        }
    }

    @Test func signInLegsAndMachineRecordAndEngineParity() throws {
        var legs = BrowserSignInLegs()
        let plain = try #require(URL(string: "https://open.spotify.com/track/1"))
        let search = try #require(URL(string: "https://example.com/search?q=swift&page=2&ref=https://other.example/ok"))
        let r1 = legs.commit(plain, after: nil); #expect(!r1)
        let r2 = legs.commit(search, after: plain); #expect(!r2)
        let oauth = try #require(URL(string: "https://accounts.example.com/login?continue=https%3A%2F%2Fidp.example.com%2Fauth%3Fclient_id%3Dabc%26redirect_uri%3Dhttps%253A%252F%252FAPP.Example.COM%252Fcb"))
        let r3 = legs.commit(oauth, after: plain); #expect(r3)
        let cbURL = try #require(URL(string: "https://app.example.com/cb"))
        let r4 = legs.commit(cbURL, after: oauth); #expect(r4)
        let r5 = legs.commit(cbURL, after: oauth); #expect(!r5)
        var pctLegs = BrowserSignInLegs()
        let pctOAuth = try #require(URL(string: "https://idp.example.com/auth?%63lient_id=abc&redirect_uri=https://Return.Test/ok"))
        let p1 = pctLegs.commit(pctOAuth, after: nil); #expect(p1)
        let p2 = pctLegs.commit(try #require(URL(string: "https://return.test/ok")), after: pctOAuth); #expect(p2)

        let validRec = try #require(URL(string: "CMUX://Remote-Browser?machine=mac-1&url=https%3A%2F%2Fexample.com%2Fa"))
        #expect(MachineBrowserRecord.matches(validRec))
        let parsed = try #require(MachineBrowserRecord(url: validRec))
        #expect(parsed.machine == "mac-1")
        #expect(parsed.initialURL?.absoluteString == "https://example.com/a")
        #expect(!BrowserAvailability.isCmuxPage(validRec))
        #expect(BrowserAvailability.isCmuxPage(try #require(URL(string: "CMUX://History"))))
        #expect(BrowserAvailability.isCmuxPage(try #require(URL(string: "CMUX-PAGE://home"))))
        #expect(!MachineBrowserRecord.matches(URL(string: "cmux://remote-browser?machine=m1&address=127.0.0.1:4103")))
        #expect(!MachineBrowserRecord.matches(URL(string: "cmux://remote-browser?machine=")))
        #expect(!MachineBrowserRecord.matches(URL(string: "cmux://remote-browser?machine")))
        #expect(MachineBrowserRecord(url: try #require(URL(string: "cmux://remote-browser?%6dachine=mac-pct")))?.machine == "mac-pct")

        for raw in ["cef", "CEF", "chromium", "ChRoMiUm", "chrome", "webkit", "WEBKIT", "safari", "SaFaRi", "web\u{212A}it", "", "edge", "firefox"] {
            let expected: DaemonBrowserEngine? = switch raw.lowercased() {
            case "cef", "chromium", "chrome": .cef
            case "webkit", "safari": .webkit
            default: nil
            }
            #expect(DaemonBrowserEngine(requested: raw) == expected)
        }
    }
}
