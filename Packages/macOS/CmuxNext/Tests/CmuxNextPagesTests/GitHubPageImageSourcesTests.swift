@testable import CmuxNextPages
import Foundation
import Testing

/// The GitHub page loads a body's images only through GitHub's image proxy (camo) and its signed
/// attachment links; every other page keeps `img-src 'self' data:`.
struct GitHubPageImageSourcesTests {
    private func imageSources(_ policy: String) -> [String] {
        let directive = policy.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("img-src ") } ?? ""
        return directive.split(separator: " ").dropFirst().map(String.init)
    }

    @Test func theGitHubPageAddsOnlyGitHubsImageHosts() {
        let sources = imageSources(PageDescriptor.github.csp.header)
        #expect(sources == ["'self'", "data:"] + PageDescriptor.githubImageSources)
        #expect(sources.allSatisfy { $0 == "'self'" || $0 == "data:" || $0.hasSuffix(".githubusercontent.com") })
        #expect(!sources.contains("https:"))
    }

    @Test func anotherPageKeepsTheStrictImagePolicy() {
        #expect(imageSources(PageCSP.strict.header) == ["'self'", "data:"])
        #expect(imageSources(PageDescriptor.markdown.csp.header) == ["'self'", "data:"])
        // A source that could split the directive is dropped.
        #expect(imageSources(PageCSP(image: ["https://a.example; script-src *", ""]).header) == ["'self'", "data:"])
    }

    @Test func onlyABuiltInPageMayAddImageSourcesAndNothingElse() {
        let wide = PageCSP(connect: ["https://a.example"], image: ["https://camo.githubusercontent.com"])
        let app = PageDescriptor(id: "com.example.app", resource: "app", namespaces: [], csp: wide)
        #expect(app.csp.header == PageCSP.strict.header)
        let builtIn = PageDescriptor(id: "cmux.github-test", resource: "github", namespaces: [], csp: wide)
        #expect(imageSources(builtIn.csp.header) == ["'self'", "data:", "https://camo.githubusercontent.com"])
        #expect(!builtIn.csp.header.contains("connect-src"))
    }

    /// Review follow-up on #38075 (F2): a built-in page's own narrowing stands. Taking its image
    /// sources must not reset inline script, which only narrows the policy, back to allowed.
    @Test func aBuiltInPageThatTurnsInlineScriptOffKeepsItOff() {
        let narrow = PageCSP(image: ["https://camo.githubusercontent.com"], inlineScript: false)
        let builtIn = PageDescriptor(id: "cmux.github-test", resource: "github", namespaces: [], csp: narrow)
        #expect(builtIn.csp.inlineScript == false)
        #expect(builtIn.csp.header.contains("script-src 'self';"))
        #expect(imageSources(builtIn.csp.header) == ["'self'", "data:", "https://camo.githubusercontent.com"])
        // Nothing else of the page's policy comes along.
        let wide = PageCSP(connect: ["https://a.example"], frame: ["https://b.example"], media: ["https://c.example"],
                           script: ["'wasm-unsafe-eval'"], inlineScript: false)
        let kept = PageDescriptor(id: "cmux.github-test", resource: "github", namespaces: [], csp: wide).csp
        #expect(kept == PageCSP(inlineScript: false))
    }
}

@Suite struct PageContractRuntimeParityTests {
    private static func referenceCSPHeader(_ csp: PageCSP) -> String {
        func clean(_ sources: [String]) -> [String] {
            sources.filter { !$0.isEmpty && !$0.contains(where: { $0 == ";" || $0 == "," || $0.isWhitespace }) }
        }
        var directives = PageCSP.base
        if !csp.inlineScript { directives[1].1.removeAll { $0 == "'unsafe-inline'" } }
        let image = clean(csp.image)
        if !image.isEmpty, let at = directives.firstIndex(where: { $0.0 == "img-src" }) {
            directives[at].1 += image
        }
        let keywords = csp.script.filter(PageCSP.allowedScriptKeywords.contains)
        if !keywords.isEmpty { directives[1].1 += keywords }
        let connect = clean(csp.connect)
        if !connect.isEmpty { directives.append(("connect-src", connect)) }
        let frame = clean(csp.frame)
        if !frame.isEmpty { directives.append(("frame-src", frame)) }
        let media = clean(csp.media)
        if !media.isEmpty { directives.append(("media-src", media)) }
        return directives.map { "\($0.0) \($0.1.joined(separator: " "))" }.joined(separator: "; ")
    }

    private static func referenceIsEntryPath(_ entry: String) -> Bool {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") }
    }

    @Test func pageIDTrustAndAppPageValidationMatchReference() {
        let ids = [
            "cmux", "CMUX", "cmux.agent", "CMUX.Settings", "cmux.future", "com.example.app",
            "COM.Example.App", "com..bad", ".leading.dot", "trailing.dot.", "nodot", "bad_char.app",
            "com.café.app", "", "a.b",
        ]
        for id in ids {
            let lowered = id.lowercased()
            #expect(PageID.isFirstParty(id) == PageID.firstParty.contains(lowered), "id=\(id)")
            let expectedReserved = PageID.firstParty.contains(lowered) || lowered == "cmux" || lowered.hasPrefix("cmux.")
            #expect(PageID.isReserved(id) == expectedReserved, "id=\(id)")
        }

        let valid = try? PageDescriptor.appPage(id: "Com.Example.My-App", resource: "r", namespaces: ["com.example.my-app.read", "COM.EXAMPLE.MY-APP.write"])
        #expect(valid?.id == "com.example.my-app")
        #expect(throws: PageID.Refusal.reservedID("CMUX.custom")) {
            _ = try PageDescriptor.appPage(id: "CMUX.custom", resource: "r", namespaces: [])
        }
        #expect(throws: PageID.Refusal.invalidID("com..app")) {
            _ = try PageDescriptor.appPage(id: "com..app", resource: "r", namespaces: [])
        }
        #expect(throws: PageID.Refusal.reservedNamespace("com.other.op")) {
            _ = try PageDescriptor.appPage(id: "com.example.app", resource: "r", namespaces: ["com.other.op"])
        }
        #expect(throws: PageID.Refusal.reservedNamespace("cmux.agent.op")) {
            _ = try PageDescriptor.appPage(id: "com.example.app", resource: "r", namespaces: ["cmux.agent.op"])
        }
    }

    @Test func pageCSPHeaderMatchesReferenceAcrossCombinations() {
        let csps: [PageCSP] = [
            .strict,
            PageCSP(inlineScript: false),
            PageCSP(connect: ["ws://127.0.0.1:*", "bad;src", "bad,src", "bad src", ""],
                    frame: ["http://127.0.0.1:*"],
                    media: ["http://127.0.0.1:*", "ok\u{00A0}bad"],
                    image: ["https://camo.githubusercontent.com", "https://bad\tsrc"],
                    script: ["'wasm-unsafe-eval'", "'unsafe-eval'"],
                    inlineScript: true),
            PageCSP(connect: ["bad;only"], frame: [""], media: ["a b"], image: ["x,y"], script: ["nope"], inlineScript: false),
            PageCSP(image: ["https://avatars.githubusercontent.com"], script: ["'wasm-unsafe-eval'"], inlineScript: false),
        ]
        for csp in csps {
            #expect(csp.header == Self.referenceCSPHeader(csp))
        }
    }

    @Test func pageDescriptorAdmitsEntryPathAndOwnsMatchReference() {
        let desc = PageDescriptor(id: "cmux.agent", resource: "agent", namespaces: ["cmux.agent."],
                                  nativeOps: ["cmux.app.action.run"], denied: ["cmux.agent.secret"])
        #expect(desc.admits("cmux.agent.send"))
        #expect(!desc.admits("cmux.agent."))
        #expect(!desc.admits("cmux.agent.secret"))
        #expect(desc.admits("cmux.app.action.run"))
        #expect(!desc.admits("cmux.other.op"))

        let entries = ["index.html", "ui/index.html", "", "/index.html", "ui/", "a//b", ".env", "ui/.hidden", "a\\b", "ui/index.html", ".\u{0301}/index.html"]
        for entry in entries {
            #expect(PageDescriptor.isEntryPath(entry) == Self.referenceIsEntryPath(entry), "entry=\(entry)")
        }

        let urls: [URL?] = [
            nil,
            URL(string: "cmux-page://cmux.agent/"),
            URL(string: "CMUX-PAGE://CMUX.AGENT/index.html"),
            URL(string: "https://cmux.agent/"),
            URL(string: "cmux-page://cmux.diff/"),
            URL(string: "cmux-page://cmux.agentx/"),
        ]
        for url in urls {
            let expected = url.map { $0.scheme?.lowercased() == PageDescriptor.scheme && $0.host?.lowercased() == desc.id.lowercased() } ?? false
            #expect(desc.owns(url) == expected, "url=\(String(describing: url))")
        }
    }
}
