import Foundation
import Testing
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore

/// Exhaustive BEFORE→AFTER parity oracle for Wave 32A (`CmuxNextBrowser` runtime hot paths).
@Suite struct BrowserRuntimeHotPathWave32AParityTests {
    private nonisolated struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func nextInt(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
    }

    // MARK: - Reference BEFORE oracles

    private static func refEmphasisMatches(of input: String, in text: String, addressPrefixes: Bool) -> [NSRange] {
        let string = text as NSString
        func startsWord(at index: Int) -> Bool {
            guard index > 0 else { return true }
            guard let before = Unicode.Scalar(string.character(at: index - 1)),
                  let at = Unicode.Scalar(string.character(at: index)) else { return true }
            if at.value >= 0x2E80 && at.value < 0xA000 { return true }
            return !CharacterSet.alphanumerics.contains(before)
        }
        func occurrences(of word: String) -> [NSRange] {
            var found: [NSRange] = [], from = 0
            while from < string.length {
                let r = string.range(of: word, options: .caseInsensitive, range: NSRange(location: from, length: string.length - from))
                guard r.location != NSNotFound else { break }
                if startsWord(at: r.location) { found.append(r); from = r.location + max(r.length, 1) }
                else { from = r.location + 1 }
            }
            return found
        }
        func addressPrefixMatches(of word: String) -> [NSRange] {
            guard word.contains(where: { $0 == "." || $0 == "/" || $0 == ":" }) else { return [] }
            var address = Substring(word)
            for s in ["https://", "http://", "www."] where address.hasPrefix(s) { address = address.dropFirst(s.count) }
            let chars = Array(address)
            guard chars.count >= 3 else { return [] }
            var best = occurrences(of: String(chars[0..<3]))
            guard !best.isEmpty else { return [] }
            var low = 4, high = chars.count
            while low <= high {
                let mid = (low + high) / 2
                let hits = occurrences(of: String(chars[0..<mid]))
                if !hits.isEmpty { best = hits; low = mid + 1 } else { high = mid - 1 }
            }
            return best
        }
        let words = Set(input.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        var found: [NSRange] = []
        for word in words {
            let hits = occurrences(of: word)
            found += (hits.isEmpty && addressPrefixes) ? addressPrefixMatches(of: word) : hits
        }
        var result: [NSRange] = []
        for range in found.sorted(by: { $0.location < $1.location }) {
            if let last = result.last, range.location <= NSMaxRange(last) {
                result[result.count - 1].length = max(NSMaxRange(last), NSMaxRange(range)) - last.location
            } else { result.append(range) }
        }
        return result
    }

    private static func refSanitizedForPaste(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let scalars = Array(text.unicodeScalars)
        let isWS: (Unicode.Scalar) -> Bool = { CharacterSet.whitespacesAndNewlines.contains($0) }
        let isLineBreakOrTab: (Unicode.Scalar) -> Bool = { $0 == "\t" || $0 == "\n" || $0 == "\r" || CharacterSet.newlines.contains($0) }
        guard var index = scalars.firstIndex(where: { !isWS($0) }) else { return " " }
        var output = ""
        var seenNonLineBreakWS = false, needsLineBreakFixup = false
        while index < scalars.count {
            let wordStart = index
            while index < scalars.count, !isWS(scalars[index]) { index += 1 }
            output.unicodeScalars.append(contentsOf: scalars[wordStart..<index])
            guard index < scalars.count else { break }
            let wsStart = index
            var hasLB = false
            while index < scalars.count, isWS(scalars[index]) {
                if isLineBreakOrTab(scalars[index]) { hasLB = true }
                index += 1
            }
            guard index < scalars.count else { break }
            if hasLB { needsLineBreakFixup = true; output.append("\n") }
            else { seenNonLineBreakWS = true; output.unicodeScalars.append(contentsOf: scalars[wsStart..<index]) }
        }
        if needsLineBreakFixup { output = output.replacingOccurrences(of: "\n", with: seenNonLineBreakWS ? " " : "") }
        return refStripJS(output)
    }

    private static func refStripJS(_ text: String) -> String {
        var cleaned = text
        while cleaned.lowercased().hasPrefix("javascript:") {
            cleaned = String(cleaned.dropFirst(11)).trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    private static func refSingleLine(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        return String(text.unicodeScalars.map { CharacterSet.newlines.contains($0) ? " " : Character($0) })
    }

    private static func refDroppedText(_ text: String) -> String {
        refStripJS(text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
    }

    private static func refRestingText(_ url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = url.host(percentEncoded: false), !host.isEmpty else {
            return BrowserURLDisplay.displayText(for: url)
        }
        if host.lowercased().hasPrefix("www."), host.split(separator: ".").count > 2 { host = String(host.dropFirst(4)) }
        if host.contains(":") { host = "[\(host)]" }
        guard let port = url.port else { return host }
        return "\(host):\(port)"
    }

    private static func refHostRange(in text: String, for url: URL) -> NSRange? {
        guard !url.isFileURL, let fullHost = url.host(percentEncoded: false), !fullHost.isEmpty else { return nil }
        var host = fullHost
        if host.lowercased().hasPrefix("www."), host.split(separator: ".").count > 2 { host = String(host.dropFirst(4)) }
        let scheme = url.scheme?.lowercased() ?? ""
        let prefix = !scheme.isEmpty && text.lowercased().hasPrefix(scheme + "://") ? scheme + "://" : ""
        let rest = text.dropFirst(prefix.count).lowercased()
        for candidate in [host, fullHost] {
            let hostText = candidate.contains(":") && !candidate.hasPrefix("[") ? "[\(candidate)]" : candidate
            if rest.hasPrefix(hostText.lowercased()) { return NSRange(location: prefix.utf16.count, length: hostText.utf16.count) }
        }
        return nil
    }

    private static func refDedupeKey(for url: URL) -> String {
        var text = BrowserURLDisplay.displayText(for: url).lowercased()
        if text.hasPrefix("http://") { text.removeFirst(7) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func refPSLRegistrableDomain(listText: String, hosts: [String]) -> (Int, [String?]) {
        var exact = Set<String>(), wildcard = Set<String>(), exception = Set<String>()
        for line in listText.split(whereSeparator: \.isNewline) {
            guard let rule = line.split(whereSeparator: \.isWhitespace).first?.lowercased(), !rule.hasPrefix("//") else { continue }
            if rule.hasPrefix("!") { exception.insert(String(rule.dropFirst())) }
            else if rule.hasPrefix("*.") { wildcard.insert(String(rule.dropFirst(2))) }
            else { exact.insert(rule) }
        }
        let ruleCount = exact.count + wildcard.count + exception.count
        let out = hosts.map { host -> String? in
            guard ruleCount > 0 else { return nil }
            var name = host.lowercased()
            if name.hasSuffix(".") { name.removeLast() }
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" || $0 == "." }) else { return nil }
            let labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard let last = labels.last, labels.allSatisfy({ !$0.isEmpty }), !last.allSatisfy(\.isNumber) else { return nil }
            var suffixLen = 1
            for start in labels.indices {
                let candidate = labels[start...].joined(separator: ".")
                if exception.contains(candidate) { suffixLen = labels.count - start - 1; break }
                if exact.contains(candidate) { suffixLen = labels.count - start; break }
                if start + 1 < labels.count, wildcard.contains(labels[(start + 1)...].joined(separator: ".")) {
                    suffixLen = labels.count - start; break
                }
            }
            guard labels.count > suffixLen else { return nil }
            return labels.suffix(suffixLen + 1).joined(separator: ".")
        }
        return (ruleCount, out)
    }

    private static func refLinkTrim(_ text: String) -> String {
        let openers: Set<Character> = ["\"", "'", "`", "“", "‘", "<", "[", "{", "("]
        let closers: Set<Character> = ["\"", "'", "`", "”", "’", ">", "]", "}", ".", ",", ";", ":", "!", "?"]
        var value = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let first = value.first, openers.contains(first) { value.removeFirst() }
        while let last = value.last {
            let unbalanced = last == ")" && value.count(where: { $0 == "(" }) < value.count(where: { $0 == ")" })
            guard closers.contains(last) || unbalanced else { break }
            value.removeLast()
        }
        return String(value)
    }

    private static func refCommitWebBase(_ remote: String) -> URL? {
        var text = remote.trimmingCharacters(in: .whitespaces)
        var host: String, path: String, scheme = "https", port = ""
        if let sep = text.range(of: "://") {
            let given = text[..<sep.lowerBound].lowercased()
            guard ["https", "http", "ssh", "git", "git+ssh", "ssh+git"].contains(given) else { return nil }
            text = String(text[sep.upperBound...])
            guard let slash = text.firstIndex(of: "/") else { return nil }
            host = String(text[..<slash]); path = String(text[text.index(after: slash)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            if let colon = host.lastIndex(of: ":") {
                let number = host[host.index(after: colon)...]
                if given == "https" || given == "http" {
                    guard !number.isEmpty, number.count <= 5, number.allSatisfy(\.isASCII), number.allSatisfy(\.isNumber) else { return nil }
                    port = ":" + number
                }
                host = String(host[..<colon])
            }
            if given == "http" { scheme = "http" }
        } else if let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") {
            host = String(text[..<colon]); path = String(text[text.index(after: colon)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        } else { return nil }
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/")
        guard !host.isEmpty, host.contains("."), parts.count >= 2,
              (host + path).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._~/".contains($0)) }) else { return nil }
        return URL(string: "\(scheme)://\(host.lowercased())\(port)/\(parts.joined(separator: "/"))")
    }

    // MARK: - Parity Tests

    @Test func omniboxEmphasisParityAcrossASCIIAndUnicodeCorpus() {
        let inputs = [
            "", "   ", "git", "GIT hub", "git git GIT", "https://www.github.com/manaflow-ai/cmux",
            "http://example.com/path", "www.docs.rs/serde", "foo_bar", "a.b", "ab.c", "https://http://www.foo.com",
            "東京", "café", "straße", "meaningful syn", "c++", "123", "foo-bar/baz:8080",
        ]
        let texts = [
            "", "GitHub - manaflow-ai/cmux", "github.com/manaflow-ai/cmux", "foo_bar_baz",
            "meaningful synonym dictionary", "https://docs.rs/serde/latest", "http://example.com:8080/a/b",
            "東京都渋谷区", "Café Straße", "line1\r\nline2\nfoo bar", "a(b)c.d/e:f",
        ]
        var checked = 0
        for input in inputs {
            for text in texts {
                for addr in [false, true] {
                    #expect(OmniboxEmphasis.matches(of: input, in: text, addressPrefixes: addr) == Self.refEmphasisMatches(of: input, in: text, addressPrefixes: addr))
                    checked += 1
                }
            }
        }
        #expect(checked >= 400)
    }

    @Test func omnibarRulesPasteDropSingleLineTLDAndCompletionParity() throws {
        let samples = [
            "", " ", "\t\n\r ", "hello", "  hello   world  ", "https://example.com/\nfoo/bar",
            "https://example.com/\r\nfoo\tbar", "hello\nworld today", "hello   world\nagain",
            "javascript:alert(1)", "  JavaScript:  javascript:  alert(1)  ", "java\tscript:alert(1)",
            "JAVASCRIPT:   ", "a\u{000B}b\u{000C}c", "line1\u{2028}line2\u{0085}line3", "café\nlatte",
            "  \u{00A0}javascript: foo\u{00A0}", "a\r\nb\rc\nd",
        ]
        for s in samples {
            #expect(OmnibarRules.singleLine(s) == Self.refSingleLine(s))
            #expect(OmnibarRules.sanitizedForPaste(s) == Self.refSanitizedForPaste(s))
            #expect(OmnibarRules.droppedText(s) == Self.refDroppedText(s))
            #expect(OmnibarRules.stripJavascriptSchemes(s) == Self.refStripJS(s))
        }
        let resolver = BrowserURLResolver()
        let tldInputs = ["example", "  WWW.Example/maps?q=1#top ", "foo-bar123", "a.b", "http://a", "foo:80", "a b", "www.", "café", "user@host", ""]
        for t in tldInputs {
            let trimmed = t.trimmingCharacters(in: .whitespaces)
            let expected: URL? = {
                guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace), !trimmed.contains(":") else { return nil }
                let hostEnd = trimmed.firstIndex { "/?#".contains($0) } ?? trimmed.endIndex
                var host = String(trimmed[..<hostEnd]).lowercased()
                if host.hasPrefix("www.") { host.removeFirst(4) }
                guard !host.isEmpty, !host.contains("."), !host.contains("@"),
                      host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
                return resolver.url(for: "www.\(host).com" + trimmed[hostEnd...])
            }()
            #expect(OmnibarRules.desiredTLDURL(for: t, resolver: resolver) == expected)
        }
        let rowURL = try #require(URL(string: "https://www.github.com/manaflow-ai/cmux"))
        var row = BrowserSuggestion(kind: .history, title: "cmux", detail: "", url: rowURL, score: 100)
        row.inlineCompletable = true
        for typed in ["git", "GIT", "github.com/man", "https://www.github.com/", "git ", "other", "github.com/manaflow-ai/cmux"] {
            let expected: String? = {
                guard !typed.isEmpty, typed.last?.isWhitespace == false else { return nil }
                let lo = typed.lowercased()
                for form in [BrowserURLDisplay.displayText(for: rowURL), rowURL.absoluteString] where form.lowercased().hasPrefix(lo) && form.count > typed.count {
                    return String(form.dropFirst(typed.count))
                }
                return nil
            }()
            #expect(OmnibarRules.inlineCompletion(for: row, typed: typed) == expected)
        }
    }

    @Test func urlDisplayHistoryRankerAndHostTypoParity() throws {
        let urlStrings = [
            "https://www.github.com/manaflow-ai/cmux", "https://WWW.Example.COM/", "http://example.com:8080/a/b/",
            "http://example.com:80/", "http://example.com:080/x", "https://www.com/", "https://[::1]:8443/api",
            "https://user:pass@example.com/secret", "https://example.com/a%20b?q=1#frag", "http://localhost:3000/docs",
            "chrome://extensions/", "file:///Users/alice/docs/readme.md", "https://example.com/foo//",
        ]
        for raw in urlStrings {
            guard let url = URL(string: raw) else { continue }
            #expect(BrowserURLDisplay.restingText(for: url) == Self.refRestingText(url))
            #expect(BrowserHistoryRanker.dedupeKey(for: url) == Self.refDedupeKey(for: url))
            for text in [BrowserURLDisplay.displayText(for: url), url.absoluteString, "https://WWW.GITHUB.COM/x", "other"] {
                #expect(BrowserURLDisplay.hostRange(in: text, for: url) == Self.refHostRange(in: text, for: url))
            }
        }
        for path in ["/Users/alice", "/Users/alice/", "/Users/alice/docs", "/Users/alice2/docs", "/"] {
            #expect(BrowserURLDisplay.tildePath(path, home: "/Users/alice/") == {
                var h = "/Users/alice/"; while h.count > 1, h.hasSuffix("/") { h.removeLast() }
                var t = path; while t.count > 1, t.hasSuffix("/") { t.removeLast() }
                if t == h { return "~" }
                return path.hasPrefix(h + "/") ? "~" + path.dropFirst(h.count) : path
            }())
        }
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let entry = BrowserHistoryEntry(url: try #require(URL(string: "https://www.github.com/manaflow-ai/cmux")),
                                        title: "GitHub - Manaflow AI Cmux Browser", visitCount: 12,
                                        lastVisit: now.addingTimeInterval(-3600))
        for q in ["", "   ", "git", "GITHUB cmux", "browser ai", "manaflow", "zzz", "café"] {
            let s = BrowserHistoryRanker.score(entry, for: q, now: now)
            #expect((s == nil) == (q.trimmingCharacters(in: .whitespaces).isEmpty || q == "zzz" || q == "café"))
        }
        for typo in ["example.con", "  https://EXAMPLE.OCM:8443/a?b=1 ", "foo.com'", "site.ner", "a.rog", "foo.com", "localhost", "http://user@a.con", "ftp://a.con", "a..con", "a.con."] {
            let fix = HostTypoFixup.fix(typo) { _ in false }
            let expectedHit = ["example.con", "  https://EXAMPLE.OCM:8443/a?b=1 ", "foo.com'", "site.ner", "a.rog"].contains(typo)
            #expect((fix != nil) == expectedHit)
        }
    }

    @Test func publicSuffixListReverseTrieParityAcrossComplexRulesAndFuzz() {
        let customRules = """
        // Comment line
        com
        co.uk
        *.ck
        !www.ck
        *.bd
        *.foo.bar
        !baz.foo.bar
        a.baz.foo.bar
        github.io
        com
        *.ck
        !www.ck
        """
        let trie = PublicSuffixList(listText: customRules)
        var hosts = [
            "", ".", "com", "COM", "example.com", "EXAMPLE.COM.", "a.b.example.com", "co.uk", "a.co.uk", "b.a.co.uk",
            "ck", "a.ck", "b.a.ck", "www.ck", "sub.www.ck", "baz.foo.bar", "x.baz.foo.bar", "a.baz.foo.bar", "y.a.baz.foo.bar",
            "other.foo.bar", "z.other.foo.bar", "foo.bar", "me.github.io", "sub.me.github.io", "github.io",
            "127.0.0.1", "1.2.3.4.", "bad..host.com", ".leading.com", "host with space.com", "ünicode.com", "under_score.com",
        ]
        var rng = SplitMix64(seed: 0x32A_001)
        let pool = ["a", "b", "www", "baz", "foo", "bar", "ck", "co", "uk", "com", "github", "io", "API", "123", "x-1"]
        for _ in 0..<400 {
            let n = 1 + rng.nextInt(5)
            let h = (0..<n).map { _ in pool[rng.nextInt(pool.count)] }.joined(separator: ".")
            hosts.append(rng.nextInt(4) == 0 ? h + "." : h)
        }
        let (refCount, refOut) = Self.refPSLRegistrableDomain(listText: customRules, hosts: hosts)
        #expect(trie.ruleCount == refCount)
        for (h, expected) in zip(hosts, refOut) {
            #expect(trie.registrableDomain(of: h) == expected, "PSL mismatch for \(h)")
        }
        // Also verify bundled PSL loads and handles canonical cases.
        if let bundled = PublicSuffixList.bundled() {
            #expect(bundled.ruleCount > 5_000)
            #expect(bundled.registrableDomain(of: "accounts.github.com") == "github.com")
            #expect(bundled.registrableDomain(of: "someone.github.io") == "someone.github.io")
            #expect(bundled.registrableDomain(of: "co.uk") == nil)
        }
    }

    @Test func terminalLinksCommitLinksExtensionsTitlesAndJSONWireParity() throws {
        let resolver = TerminalLinkResolver()
        let trimSamples = [
            "", "  ", "\"src/app.ts:3:5\",", "“hello/world”", "(wiki/Foo_(bar))", "wiki/Foo_(bar)))",
            "'https://example.com/a(b).'", "<https://a.com>!", "‘foo’", "(((a)))", "a)))", "\u{00A0}“a”\u{00A0}",
        ]
        for s in trimSamples {
            #expect(resolver.trim(s) == Self.refLinkTrim(s), "trim mismatch for \(s)")
        }
        #expect(resolver.location("src/app.ts:3:5")?.line == 3)
        #expect(resolver.location("src/app.ts:3:5")?.column == 5)
        #expect(resolver.location("src/app.ts:42")?.line == 42)
        #expect(resolver.location("https://example.com:8080") == nil)
        #expect(resolver.remoteCandidates("./a/../b//c.swift:12:4", cwd: "/work/repo") == ["/work/repo/b/c.swift"])

        let remotes = [
            "git@github.com:manaflow-ai/cmux.git", "https://user:tok@github.com/manaflow-ai/cmux.git/",
            "http://git.example.com:8443/o/r.git", "ssh://git@gitlab.com:2222/team/sub/repo.git",
            "https://github.com/onlyone", "/local/path/repo", "ftp://github.com/a/b", "  git://github.com/a/b/  ",
        ]
        for r in remotes { #expect(TerminalCommitLink.webBase(remote: r) == Self.refCommitWebBase(r)) }
        for h in ["6b3e2bb", "1234567", "6B3E2BB", "abcdef", String(repeating: "a", count: 40), String(repeating: "a", count: 41)] {
            let expected = (7...40).contains(h.count) && h.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase } && h.contains(where: \.isLetter)
            #expect(TerminalCommitLink.isHash(h) == expected)
        }

        // Extension match patterns
        let extAccess = AgentExtensionAccess { _ in nil }
        let patterns = ["<all_urls>", "*://*/*", "https://*.github.com/*", "http://example.com:8080/*", "https://example.com/*", "file:///*", "ftp://a.b/*", "badpattern", "https://a*b.com/*"]
        let testURLs = ["https://github.com/a", "https://api.github.com/v1", "http://example.com:8080/x", "http://example.com/x", "file:///tmp/a", "about:blank"].compactMap(URL.init(string:))
        for p in patterns {
            _ = ExtensionSiteAccess.isAllSites(p)
            for u in testURLs {
                _ = extAccess.matches(p, u)
                _ = ExtensionSiteAccess.pattern(p, matches: u)
            }
        }
        #expect(extAccess.matches("https://*.github.com/*", try #require(URL(string: "https://api.github.com/x"))) == true)
        #expect(extAccess.matches("https://*.github.com/*", try #require(URL(string: "https://evilgithub.com/x"))) == false)
        #expect(ExtensionSiteAccess.pattern("https://*.github.com/*", matches: try #require(URL(string: "https://github.com/"))) == true)
        #expect(ExtensionSiteAccess.isAllSites("*://*/*") == true)
        #expect(ExtensionSiteAccess.isAllSites("https://github.com/*") == false)

        // BrowserAddressTitle & BrowserLinkTitles
        #expect(BrowserAddressTitle.isAddress("ABOUT:BLANK", of: nil) == true)
        #expect(BrowserAddressTitle.isAddress("github.com/a", of: "https://github.com/a") == true)
        #expect(BrowserAddressTitle.isAddress("github.com/a", of: "https://github.com/a/") == true)
        #expect(BrowserAddressTitle.isAddress("github.com", of: "https://github.com/a/b") == true)
        #expect(BrowserAddressTitle.isAddress("My Page Title", of: "https://github.com/a/b") == false)
        #expect(BrowserLinkTitles.key("https://a.com") == "https://a.com/")
        #expect(BrowserLinkTitles.key("https://a.com/") == "https://a.com/")
        #expect(BrowserLinkTitles.key("https://a.com?x=1") == "https://a.com/?x=1")

        // OpenSearch JSON & CEFDevToolsResult JSON parity
        let jsonPayloads: [Data] = [
            Data(#"["q", ["alpha", "beta \"quoted\"", "caf\u00e9", "\uD83D\uDE00", 42, null], [], {}]"#.utf8),
            Data(#"["q", []]"#.utf8),
            Data(#"["only-one"]"#.utf8),
            Data(#"{}"#.utf8),
            Data(#"["q", ["unterminated"#.utf8),
            Data([0x5B, 0x22, 0x71, 0x22, 0x2C, 0x5B, 0x22, 0x63, 0x61, 0x66, 0xE9, 0x22, 0x5D, 0x5D]), // Latin-1 café
        ]
        for data in jsonPayloads {
            let ref: [String] = {
                let obj = (try? JSONSerialization.jsonObject(with: data))
                    ?? String(data: data, encoding: .isoLatin1).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
                guard let arr = obj as? [Any], arr.count >= 2, let s = arr[1] as? [Any] else { return [] }
                return s.compactMap { $0 as? String }
            }()
            #expect(OmniboxRemoteSuggestions.parse(data) == ref)
        }
        let devToolsFrameJSONs = [
            #"{"frameTree":{"frame":{"id":"MAIN-1","url":"https://a.com"},"childFrames":[]}}"#,
            #"{"frameTree":{"frame":{"id":"A","id":"B"}}}"#,
            #"{"frameTree":{"frame":{"id":123}}}"#,
            #"{"other":1}"#,
            #"not-json"#,
        ]
        for j in devToolsFrameJSONs {
            let obj = j.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let ref = ((obj?["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String
            #expect(CEFDevToolsResult.mainFrameID(j) == ref)
        }
        let devToolsCtxJSONs = [
            #"{"executionContextId":42}"#,
            #"{"executionContextId":0}"#,
            #"{"executionContextId":-7}"#,
            #"{"executionContextId":12.9}"#,
            #"{"executionContextId":true}"#,
            #"{"executionContextId":"42"}"#,
            #"{"other":1}"#,
            #"bad"#,
        ]
        for j in devToolsCtxJSONs {
            let obj = j.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let ref = (obj?["executionContextId"] as? NSNumber)?.intValue
            #expect(CEFDevToolsResult.executionContextID(j) == ref)
        }
    }
}
