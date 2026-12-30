import Foundation
import Testing
@testable import CmuxNextAgentPane

struct AgentPaneHotPathParityTests {
    // MARK: - Reference implementations (exact pre-optimization logic)

    private static let refWhole: [NSRegularExpression] = [
        "-----" + #"BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"\b(sk|pk|rk)-[A-Za-z0-9_-]{16,}"#,
        #"\b(ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bglpat-[A-Za-z0-9_-]{16,}"#,
        #"\bxox[abposr]-[A-Za-z0-9-]{10,}"#,
        #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#,
        #"\bAIza[0-9A-Za-z_-]{30,}"#,
        #"\bnpm_[A-Za-z0-9]{30,}"#,
        #"(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let refBearer = try? NSRegularExpression(pattern: #"(?i)(\b(?:bearer|basic)\s+)([^\s"',;]{4,})"#)
    private static let refValued = try? NSRegularExpression(
        pattern: #"(?i)(\b[a-z0-9_.-]*(?:api[_-]?key|token|secret|passw(?:or)?d|pwd|credential|auth(?:orization)?)[a-z0-9_.-]*["']?\s*[:=]\s*["']?)([^\s"',;]{4,})"#
    )

    private static func refScrub(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        for pattern in refWhole {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: FeedSecretScrubber.marker)
        }
        for pattern in [refBearer, refValued].compactMap({ $0 }) {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1\(FeedSecretScrubber.marker)")
        }
        return out
    }

    private static let refCSSComment = try? NSRegularExpression(pattern: #"/\*[\s\S]*?(\*/|$)"#)

    private static func refReachesOut(_ text: String) -> Bool {
        if text.contains("\\") { return true }
        let bare = refCSSComment?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "") ?? text
        let compact = bare.lowercased().filter { !$0.isWhitespace && $0 != "\"" && $0 != "'" }
        if ["@import", "image-set(", "src("].contains(where: { compact.contains($0) }) { return true }
        return compact.components(separatedBy: "url(").dropFirst().contains { !$0.hasPrefix("#") }
    }

    private static func refContainsPath(root: String, path: String) -> Bool {
        let rootParts = root.split(separator: "/", omittingEmptySubsequences: true)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        return pathParts.count >= rootParts.count && zip(rootParts, pathParts).allSatisfy { $0 == $1 }
    }

    private static func refForbidden(_ text: String, allowNewlines: Bool) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0 || v == 0x0D || v == 0x1B || v == 0x08 || v == 0x7F { return true }
            if v < 0x20 { if allowNewlines && v == 0x0A { continue }; return true }
            if (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 { return true }
            if v == 0x061C || (0x200E...0x200F).contains(v) || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
            if v == 0x115F || v == 0x1160 || v == 0x3164 || v == 0xFFA0 || v == 0x2800 { return true }
            if scalar.properties.generalCategory == .spaceSeparator && v != 0x20 { return true }
            if scalar.properties.generalCategory == .format { return true }
        }
        return false
    }

    // MARK: - 1. FeedSecretScrubber parity

    @Test func feedSecretScrubberMatchesReferenceAcrossAllSecretShapesAndUnicode() {
        let pem = "-----" + "BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA1234\n-----" + "END RSA PRIVATE KEY-----"
        let pemOpen = "-----" + "BEGIN EC PRIVATE KEY-----\ntruncated_payload"
        let samples = [
            "",
            "Build succeeded in 1.4s — 42 tests passed! 🎉",
            String(repeating: "Finished step 12 of 15 with status ok. ", count: 200),
            "key: \(pem) done",
            "open \(pemOpen)",
            "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U ok",
            "openai sk-1234567890abcdef1234 and pk-abcdef1234567890 and rk-1234567890ABCDEF",
            "gh ghp_12345678901234567890 gho_12345678901234567890 ghs_12345678901234567890 ghu_12345678901234567890 ghr_12345678901234567890",
            "pat github_pat_1234567890_abcdefghij",
            "gl glpat-1234567890abcdef",
            "slack xoxb-1234567890 xoxp-abcdefghij xoxa-1234567890 xoxo-1234567890 xoxs-1234567890 xoxr-1234567890",
            "aws AKIA1234567890ABCDEF and ASIA0987654321FEDCBA",
            "gcp AIzaSyA123456789012345678901234567890",
            "npm npm_123456789012345678901234567890",
            "url https://alice:hunter2@example.com/repo.git and plain https://example.com/path",
            "Authorization: Bearer abcdef123456 and BASIC dXNlcjpwYXNz",
            "api_key=abcd1234 token: \"xyz9876\" my_secret='s3cr3t' passwd=letmein password: \"qwerty\" pwd=1234 credential=cred1 auth=tok1 authorization: tok2",
            "unicode fold: ba\u{017F}ic secret123 and to\u{212A}en=abcd1234 and pa\u{017F}sword: wxyz9876",
            "benign words: basic without token, key without value, a:b, foo@bar.com, http://example.com",
        ]
        for sample in samples {
            #expect(FeedSecretScrubber.scrub(sample) == Self.refScrub(sample), "mismatch for: \(sample.prefix(60))")
        }
        // scrubPrefix parity for short, exact, and over-window strings (including multibyte Unicode)
        let short = "hello token=abcd1234"
        #expect(FeedSecretScrubber.scrubPrefix(short) == Self.refScrub(String(short.prefix(FeedSecretScrubber.window))))
        let longASCII = String(repeating: "a", count: FeedSecretScrubber.window - 5) + "token=secret12345"
        #expect(FeedSecretScrubber.scrubPrefix(longASCII) == Self.refScrub(String(longASCII.prefix(FeedSecretScrubber.window))))
        let longEmoji = String(repeating: "🎉", count: FeedSecretScrubber.window + 10)
        #expect(FeedSecretScrubber.scrubPrefix(longEmoji) == Self.refScrub(String(longEmoji.prefix(FeedSecretScrubber.window))))
    }

    // MARK: - 2. AcpmuxRequestIds + AcpmuxPaneMethods.rawID parity

    @Test func requestIdsValueSpliceAndRawIDMatchReference() throws {
        let rawSamples = [
            "0", "1", "42", "999999999999999999", "-1", "-42", " 42 ", "\t0\n", "01", "1.5",
            "\"\"", "\"req-1\"", "\"hello world\"", "\"café 🎉\"", "\"a\\\"b\"", "\"a\\nb\"",
            "true", "false", "null", "", "   ", "{bad", "\"unclosed", "\"ctrl\u{0001}\"",
        ]
        for raw in rawSamples {
            let actual = AcpmuxRequestIds.value(raw)
            let expected = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])
            #expect((actual == nil) == (expected == nil), "nil mismatch for \(raw.debugDescription)")
            if let a = actual as? NSNumber, let e = expected as? NSNumber {
                #expect(a == e && CFGetTypeID(a) == CFGetTypeID(e))
            } else if let a = actual as? String, let e = expected as? String {
                #expect(a == e)
            }
        }

        // rawID parity vs JSONSerialization.data(withJSONObject: [s])
        let idStrings = [
            "", "req-1", "a/b/c", "quote\"here", "back\\slash",
            "ctrl:\u{0000}\u{0001}\u{0007}\u{0008}\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{001F}",
            "unicode café 🚀 \u{2028}\u{2029} \u{007F}",
        ]
        for s in idStrings {
            let refData = try JSONSerialization.data(withJSONObject: [s])
            let ref = String(String(decoding: refData, as: UTF8.self).dropFirst().dropLast())
            #expect(AcpmuxPaneMethods.rawID(s) == ref, "rawID mismatch for \(s.debugDescription)")
        }
        #expect(AcpmuxPaneMethods.rawID(42) == "42")
        #expect(AcpmuxPaneMethods.rawID(true) == nil)

        // Large pass-through reply with nested "method" fields and escaped quotes
        let ids = AcpmuxRequestIds()
        let relayID = try #require(ids.begin(pageID: "777", method: "_acpmux/events"))
        let chunk = String(repeating: #"{"method":"nested","text":"a\"b\\c hello world 0123456789"},"#, count: 400)
        let frame = #"{"jsonrpc":"2.0","id":\#(relayID),"result":{"events":[\#(chunk){"ok":true}]}}"#
        guard case .reply(let spliced, let replyTo) = ids.toPage(frame) else {
            Issue.record("expected .reply")
            return
        }
        #expect(replyTo == "_acpmux/events")
        #expect(spliced == frame.replacingOccurrences(of: "\"id\":\(relayID)", with: "\"id\":777"))
    }

    // MARK: - 3. AgentPaneSVGSanitizer parity

    @Test func svgSanitizerReachesOutEscapeAndSanitizeMatchReference() {
        let cssSamples = [
            "",
            "M 10 20 L 30 40 Z",
            "fill: #ff00aa; stroke-width: 2px;",
            "url(#grad1)",
            "url(  \"#grad1\" )",
            "url(' #id-2 ')",
            "url(/* comment */ #grad1)",
            "url(#a) url(#b)",
            "url(http://evil.example/x.png)",
            "url(https://evil.example/x.png)",
            "url(data:image/png;base64,AAAA)",
            "url(",
            "url(#a) url(",
            "url(url(#x))",
            "u/*split*/rl(http://evil.example)",
            "U\tR\nL( 'http://evil' )",
            "@import 'evil.css';",
            "@IM/*c*/PORT \"evil.css\"",
            "background: image-set(\"a.png\" 1x);",
            "src(\"evil.woff2\")",
            "u\\72l(http://evil)",
            "/* comment with \\ backslash */ fill: red;",
            "/* unclosed comment url(evil)",
            "url(\u{00A0}#ok)",
            "url(\u{00A0}http://evil)",
            "\u{017F}rc(evil)",
        ]
        for s in cssSamples {
            #expect(AgentPaneSVGSanitizer.reachesOut(s) == Self.refReachesOut(s), "reachesOut mismatch for: \(s.debugDescription)")
        }

        let escapeSamples = ["", "plain text 123", "a & b < c > d \"e\"", "&&&&", "café <tag> \"🚀\""]
        for s in escapeSamples {
            let ref = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            #expect(AgentPaneSVGSanitizer.escape(s) == ref)
        }

        let svg = """
        <svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg" xmlns:xl="http://www.w3.org/1999/xlink">
          <style>.a { fill: url(#g1); }</style>
          <style>@import "https://evil.example/x.css";</style>
          <script>alert(1)</script>
          <a href="https://evil.example" target="_blank" onclick="x()"><path d="M0 0 L10 10" fill="url(#g1)" xl:href="#ok"/></a>
          <text x="1" y="2">a &amp; b &lt; c</text>
        </svg>
        """
        let clean = AgentPaneSVGSanitizer.sanitize(Data(svg.utf8)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(clean.contains("<g>"))
        #expect(!clean.contains("script"))
        #expect(!clean.contains("onclick"))
        #expect(!clean.contains("@import"))
        #expect(clean.contains("fill=\"url(#g1)\""))
        #expect(clean.contains("xlink:href=\"#ok\""))
        #expect(clean.contains("a &amp; b &lt; c"))
    }

    // MARK: - 4. AgentPaneComposerCopy parity

    @Test func composerCopyHTMLAndItemParsingMatchReference() async {
        let samples = ["", "plain prompt", "a & b < c > d \"quote\"", String(repeating: "x < y & z > \"q\" 🎉\n", count: 50)]
        for s in samples {
            let refNoQ = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let refQ = refNoQ.replacingOccurrences(of: "\"", with: "&quot;")
            #expect(AgentPaneImageCopies.escapeHTML(s, escapeQuotes: false) == refNoQ)
            #expect(AgentPaneImageCopies.escapeHTML(s, escapeQuotes: true) == refQ)
        }
        let html = await AgentPaneImageCopies.composerHTML("a < b & c > \"d\"", copyID: "cid", order: "0,1\"<>&", files: ["a\"b.png", nil])
        #expect(html.contains("a &lt; b &amp; c &gt; \"d\""))
        #expect(html.contains("data-cmux-composer-order=\"0,1&quot;&lt;&gt;&amp;\""))
        #expect(html.contains("data-cmux-composer-files=\"[&quot;a\\&quot;b.png&quot;,null]\""))

        #expect(AgentPaneComposerCopyItem(json: ["name": "a.txt", "mimeType": "text/plain", "text": "hi"]) != nil)
        #expect(AgentPaneComposerCopyItem(json: ["name": "a.txt", "mimeType": "text/plain", "text": "hi", "path": "/tmp/a"]) == nil)
        #expect(AgentPaneComposerCopyItem(json: ["name": "a.txt", "mimeType": "text/plain", "text": "hi", "extra": 1]) == nil)
        #expect(AgentPaneComposerCopyItem(json: ["name": "a.txt", "mimeType": "text/plain"]) == nil)
    }

    // MARK: - 5. AcpmuxPathPolicy parity

    @Test func pathPolicyContainsAndNamesFolderMatchReference() {
        let pairs: [(String, String)] = [
            ("/", "/"), ("/", "/a/b"), ("/a/b", "/a/b"), ("/a/b", "/a/b/c"), ("/a/b", "/a/bc"),
            ("/a/b/", "/a/b/c"), ("//a//b//", "/a/b/c"), ("/a/b/c", "/a/b"), ("", "/a"), ("/a", ""),
            ("/caf\u{00E9}", "/cafe\u{0301}/sub"), ("/cafe\u{0301}", "/caf\u{00E9}/sub"),
            ("/a", "/a\u{0301}"), ("/a\u{0301}", "/a"), ("/a/b", "/a/b\u{0301}"),
        ]
        for (root, path) in pairs {
            #expect(AcpmuxPathPolicy.contains(root: root, path: path) == Self.refContainsPath(root: root, path: path),
                    "contains mismatch root=\(root.debugDescription) path=\(path.debugDescription)")
        }
        for key in AcpmuxPathPolicy.keys {
            #expect(AcpmuxPathPolicy.namesFolder(["outer": [["inner": [key: "/tmp"]]]]) == true)
        }
        #expect(AcpmuxPathPolicy.namesFolder(["a": 1, "b": ["c": "hello", "d": [1, 2, 3]]]) == false)
    }

    // MARK: - 6. AgentPaneRenderAction parity

    @Test func renderActionForbiddenCommandAndLoopbackMatchReference() {
        for v: UInt32 in 0..<128 {
            let s = "ok" + String(UnicodeScalar(v)!) + "end"
            #expect(AgentPaneRenderActionValidator.containsForbiddenCharacters(s, allowNewlines: false) == Self.refForbidden(s, allowNewlines: false))
            #expect(AgentPaneRenderActionValidator.containsForbiddenCharacters(s, allowNewlines: true) == Self.refForbidden(s, allowNewlines: true))
        }
        for extra in ["café 🚀", "a\u{00A0}b", "a\u{200B}b", "a\u{202E}b", "a\u{2028}b", "a\u{2800}b", "a\u{0085}b"] {
            #expect(AgentPaneRenderActionValidator.containsForbiddenCharacters(extra, allowNewlines: true) == Self.refForbidden(extra, allowNewlines: true))
        }

        #expect(AgentPaneRenderActionValidator.validateCommand("git status\ngit diff") == "git status\ngit diff")
        #expect(AgentPaneRenderActionValidator.validateCommand("") == nil)
        #expect(AgentPaneRenderActionValidator.validateCommand("   \n  \n ") == nil)
        let maxSpaces = AgentPaneRenderActionValidator.maximumConsecutiveSpaces
        #expect(AgentPaneRenderActionValidator.validateCommand("a" + String(repeating: " ", count: maxSpaces + 1) + "b") == nil)
        #expect(AgentPaneRenderActionValidator.validateCommand("a" + String(repeating: " ", count: maxSpaces) + "b") != nil)
        let maxBlanks = AgentPaneRenderActionValidator.maximumConsecutiveBlankLines
        #expect(AgentPaneRenderActionValidator.validateCommand("a" + String(repeating: "\n", count: maxBlanks + 2) + "b") == nil)
        #expect(AgentPaneRenderActionValidator.validateCommand("a" + String(repeating: "\n", count: maxBlanks + 1) + "b") != nil)
        #expect(AgentPaneRenderActionValidator.validateCommand("echo café") == "echo café")
        #expect(AgentPaneRenderActionValidator.validateCommand(String(repeating: "a", count: AgentPaneRenderActionValidator.maximumCommandBytes + 1)) == nil)

        #expect(AgentPaneRenderActionValidator.isLoopbackHost("::1") == true)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("::") == true)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("::ffff:127.0.0.1") == true)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("::ffff:0.0.0.0") == true)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("::ffff:8.8.8.8") == false)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("2001:db8::1") == false)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("127.0.0.5") == true)
        #expect(AgentPaneRenderActionValidator.isLoopbackHost("1.1.1.1") == false)
    }

    // MARK: - 7. LastPicks, ProjectRepo, ImageCopies parity

    @Test func lastPicksProjectRepoAndImageCopiesMatchReference() throws {
        let repoRegex = try NSRegularExpression(pattern: #"^[^/\s]+/[^/\s]+$"#)
        let cloudRegex = try NSRegularExpression(pattern: #"^github:[^/\s]+/[^/\s]+$"#)
        let repoSamples = [
            "", "a", "a/", "/b", "a/b", "a/b/c", "manaflow-ai/cmux", "a/b\n", "a/b\n\n",
            "a b/c", "a/b c", "a\tb/c", "café/repo", "a\u{00A0}b/c",
        ]
        for s in repoSamples {
            let refRepo = repoRegex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
            #expect(AgentPaneLastPicks.isValidRepoFullName(s) == refRepo, "repo mismatch for \(s.debugDescription)")
            let cloud = "github:" + s
            let refCloud = cloudRegex.firstMatch(in: cloud, range: NSRange(cloud.startIndex..., in: cloud)) != nil
            #expect(AgentPaneRememberedPick.isCloudPick(cloud) == refCloud, "cloud mismatch for \(cloud.debugDescription)")
        }

        let configs = [
            "[core]\n\tbare = true\n",
            "[CORE]\n  bare = TRUE \r\n",
            "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:manaflow-ai/cmux.git\n",
            "[remote \"origin\"]\n  URL = https://github.com/org/repo.git  \n",
            "[remote \"upstream\"]\n\turl = https://github.com/other/repo.git\n",
            "[core]\n\tbare = true\n[remote \"origin\"]\n\turl = https://github.com/café/repo.git\n",
        ]
        for cfg in configs {
            let refBare: Bool = {
                var inCore = false
                for raw in cfg.split(whereSeparator: \.isNewline) {
                    let line = raw.trimmingCharacters(in: .whitespaces).lowercased()
                    if line.hasPrefix("[") { inCore = line.replacingOccurrences(of: " ", with: "") == "[core]"; continue }
                    if inCore, line.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "") == "bare=true" { return true }
                }
                return false
            }()
            let refOrigin: String? = {
                var inOrigin = false
                for raw in cfg.split(whereSeparator: \.isNewline) {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix("[") { inOrigin = line.replacingOccurrences(of: " ", with: "").lowercased() == "[remote\"origin\"]"; continue }
                    guard inOrigin, let eq = line.firstIndex(of: "="),
                          line[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "url" else { continue }
                    return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                }
                return nil
            }()
            #expect(AgentPaneProjectRepoReader.isBare(cfg) == refBare)
            #expect(AgentPaneProjectRepoReader.origin(cfg) == refOrigin)
        }

        let extRegex = try NSRegularExpression(pattern: "\\.[A-Za-z0-9]{1,5}$")
        let trimSet = CharacterSet(charactersIn: ".- ").union(.whitespacesAndNewlines)
        let names = [
            "screenshot.png", "photo.jpeg", "archive.123456", "a..png", "foo.png\n",
            "../evil/path:name\\x.webp", "...---...", "", "   ",
            String(repeating: "a", count: 120) + ".png", "café\u{200B}test.png",
        ]
        for name in names {
            var ref = extRegex.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: "")
            var scalars = String.UnicodeScalarView()
            for scalar in ref.unicodeScalars where scalar.properties.generalCategory != .format {
                scalars.append(CharacterSet.controlCharacters.contains(scalar) || "/:\\".unicodeScalars.contains(scalar) ? "-" : scalar)
            }
            ref = String(scalars).trimmingCharacters(in: trimSet)
            if !ref.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { ref = "Image" }
            while ref.utf8.count > AgentPaneImageCopies.maximumNameBytes { ref.removeLast() }
            #expect(AgentPaneImageCopies.baseName(name) == ref, "baseName mismatch for \(name.debugDescription)")
        }
    }
}
