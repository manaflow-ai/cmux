@testable import CmuxNextCodeRouter
import CryptoKit
import Foundation
import Testing

/// Exhaustive BEFORE-vs-AFTER parity tests for `CmuxNextCodeRouter` runtime hot paths:
/// `EmailRedaction`, `AccountJSONRedactor`, `AccountLabeler`, `AccountLabel`,
/// `CodexAccountIdentity`, `MiniTOML`, `CodexProviderConfig`, `JWTClaims`,
/// `CredentialResolver`, `ProviderDetector`, `DetectionEnvironment`, and `CodeRouterClient`.
struct CodeRouterRuntimeHotPathParityTests {
    private struct XorShift64 {
        var state: UInt64 = 0x5A17_C0DE_27C0_1234
        mutating func next() -> UInt64 {
            var x = state; x ^= x << 13; x ^= x >> 7; x ^= x << 17; state = x; return x
        }
        mutating func pick<T>(_ values: [T]) -> T { values[Int(next() % UInt64(values.count))] }
    }

    // MARK: - Verbatim Unmodified BEFORE Reference Helpers

    private struct BeforeReference {
        static let markers = ["@", "\u{FF20}", "\u{FE6B}", "%40", "%2540"]
        static let openers = Set("([{<")
        static let closers = Set(")]}>'.,;:!?")

        static func containsEmail(_ text: String) -> Bool {
            markers.contains { text.range(of: $0, options: .literal) != nil }
        }

        static func redactEmails(inBody text: String) -> String {
            var decoded = text
            for escape in ["\\u0040", "&#64;", "&#x40;", "&#X40;", "&commat;"] {
                decoded = decoded.replacingOccurrences(of: escape, with: "@", options: .caseInsensitive)
            }
            return redactEmails(in: decoded)
        }

        static func redactEmails(in text: String) -> String {
            guard containsEmail(text) else { return text }
            var output = "", run = "", quoted = false
            func flush() { output += containsEmail(run) ? shorten(run: run) : run; run = "" }
            for ch in text {
                if ch == "\"" { quoted.toggle() }
                if ch.isWhitespace, !quoted { flush(); output.append(ch) } else { run.append(ch) }
            }
            flush()
            return output
        }

        static func redact(identity: String) -> String {
            let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
            if containsEmail(trimmed) { return shorten(run: trimmed, keepingPunctuation: false) }
            return trimmed.first.map { "\($0)…" } ?? "…"
        }

        static func shorten(run: String, keepingPunctuation: Bool = true) -> String {
            var core = Substring(run)
            let prefix = String(core.prefix { openers.contains($0) })
            core = core.dropFirst(prefix.count)
            var suffix = ""
            while let last = core.last, closers.contains(last) { suffix = String(last) + suffix; core = core.dropLast() }
            let marker = markers.compactMap { core.range(of: $0, options: .literal) }.min { $0.lowerBound < $1.lowerBound }
            let local = marker.map { core[..<$0.lowerBound] } ?? core
            let domain = marker.map { core[$0.upperBound...] } ?? ""
            let initCh: (Substring) -> String = { $0.first { $0.isLetter || $0.isNumber }.map(String.init) ?? "" }
            let short = initCh(local) + "…@" + initCh(domain) + "…"
            return keepingPunctuation ? prefix + short + suffix : short
        }

        static func isAccountEndpoint(_ path: String) -> Bool {
            let trimmed = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
            return ["/api/coderouter/accounts", "/api/coderouter/claude-upstream"].contains { trimmed == $0 || trimmed.hasPrefix($0 + "/") }
        }

        static func base32(_ bytes: [UInt8]) -> String {
            let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
            var output = "", buffer: UInt32 = 0, bits = 0
            for byte in bytes {
                buffer = (buffer << 8) | UInt32(byte); bits += 8
                while bits >= 5 { output.append(alphabet[Int((buffer >> UInt32(bits - 5)) & 31)]); bits -= 5 }
            }
            if bits > 0 { output.append(alphabet[Int((buffer << UInt32(5 - bits)) & 31)]) }
            return output
        }

        static func handle(salt: Data, namespace: String, identity: String) -> String {
            let normalized = identity.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let mac = HMAC<SHA256>.authenticationCode(for: Data("\(namespace):\(normalized)".utf8), using: SymmetricKey(data: salt))
            return "acct_" + base32(Array(Array(mac).prefix(16)))
        }

        static func decodeBase64URL(_ text: String) -> Data? {
            var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            return Data(base64Encoded: base64)
        }

        static func keyPath(_ text: String) -> [String] {
            var parts: [String] = [], current = "", quote: Character?
            for ch in text {
                if let open = quote { if ch == open { quote = nil } else { current.append(ch) } }
                else if ch == "\"" || ch == "'" { quote = ch }
                else if ch == "." { parts.append(current.trimmingCharacters(in: .whitespaces)); current = "" }
                else { current.append(ch) }
            }
            parts.append(current.trimmingCharacters(in: .whitespaces))
            return parts.contains(where: \.isEmpty) ? [] : parts
        }

        static func withoutWhitespace(_ secret: String) -> String {
            String(String.UnicodeScalarView(secret.unicodeScalars.filter { scalar in
                !scalar.properties.isWhitespace && ![0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF].contains(scalar.value)
            }))
        }

        static func iniProfiles(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).compactMap { raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
                let name = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("sso-session") || name.hasPrefix("services") { return nil }
                let profile = name.hasPrefix("profile ") ? String(name.dropFirst(8)).trimmingCharacters(in: .whitespaces) : name
                return profile.isEmpty ? nil : profile
            }
        }

        static func codexUsesKeyring(_ text: String) -> Bool {
            text.split(whereSeparator: \.isNewline).contains { line in
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 && parts[0] == "cli_auth_credentials_store"
                    && ["keyring", "auto"].contains(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            }
        }

        static func pathSegment(_ value: String) -> String? {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "/?#")
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty,
                  encoded != ".", encoded != ".." else { return nil }
            return encoded
        }
    }

    // MARK: - Parity Tests

    @Test func emailRedactionParityAcrossEdgeAndFuzzedInputs() {
        let samples = [
            "", " ", "\t\r\n", "hello world", "no email 100% %41 %2541",
            "alice@example.com", "(alice@example.com).", "[<\"john doe\"@example.com>];",
            "jörg@bücher.de", "ユーザー＠例.jp", "small﹫domain.org", "enc%40example.com", "dbl%2540example.com",
            "user\\u0040example.com", "user\\U0040example.com", "user&#64;example.com",
            "user&#x40;example.com", "user&#X40;example.com", "user&commat;example.com", "user&CoMmAt;example.com",
            "user&commat;\u{0301}example.com", "user\\u0040\u{0301}example.com",
            "a@\u{0301}b", "(\u{0301}a@b.com)\u{0301}", "(((a@b)))...",
            "\"unterminated quote a@b.com", "\"a b\"@c.com plain word", "foo\r\nbar@baz.io\r\nqux",
            "   \u{00A0}alice@example.com\u{3000}  ", "@", "@@", "a@", "@b", "(@)", "...@...",
            "a%40b%2540c@d", "日本語 user@例え.jp 終わり", "🎉@🚀.dev", "text &amp; \\u0041 %20 \u{FF21}",
        ]
        for s in samples {
            #expect(EmailRedaction.containsEmail(s) == BeforeReference.containsEmail(s))
            #expect(EmailRedaction.redactEmails(in: s) == BeforeReference.redactEmails(in: s))
            #expect(EmailRedaction.redactEmails(inBody: s) == BeforeReference.redactEmails(inBody: s))
            #expect(EmailRedaction.redact(identity: s) == BeforeReference.redact(identity: s))
            #expect(EmailRedaction.shorten(run: s, keepingPunctuation: true) == BeforeReference.shorten(run: s, keepingPunctuation: true))
            #expect(EmailRedaction.shorten(run: s, keepingPunctuation: false) == BeforeReference.shorten(run: s, keepingPunctuation: false))
        }
        var rng = XorShift64()
        let atoms = ["a", "Z", "9", " ", "\t", "\n", "\r\n", "\"", "(", ")", "[", "]", "{", "}", "<", ">", ".", ",", ";", ":", "!", "?", "'",
                     "@", "\u{FF20}", "\u{FE6B}", "%40", "%2540", "%25", "\\u0040", "&#64;", "&#x40;", "&commat;", "&COMMAT;",
                     "é", "e\u{0301}", "\u{0301}", "日", "\u{00A0}", "user", "example.com"]
        for _ in 0..<400 {
            let count = Int(rng.next() % 12) + 1
            var s = ""
            for _ in 0..<count { s += rng.pick(atoms) }
            #expect(EmailRedaction.containsEmail(s) == BeforeReference.containsEmail(s))
            #expect(EmailRedaction.redactEmails(in: s) == BeforeReference.redactEmails(in: s))
            #expect(EmailRedaction.redactEmails(inBody: s) == BeforeReference.redactEmails(inBody: s))
            #expect(EmailRedaction.redact(identity: s) == BeforeReference.redact(identity: s))
        }
    }

    @Test func accountLabelerAndEndpointAndIdentityParity() throws {
        let salt = Data((0..<32).map { UInt8(($0 &* 7 &+ 3) & 0xFF) })
        let labeler = AccountLabeler(salt: salt)
        var rng = XorShift64()
        for len in 0...32 {
            let bytes = (0..<len).map { _ in UInt8(rng.next() & 0xFF) }
            #expect(AccountLabeler.base32(bytes) == BeforeReference.base32(bytes))
        }
        let identities = [
            "", " ", "  Alice@Example.COM \n", "user_123", "CAFE\u{0301}@example.com", "CAF\u{00C9}@example.com",
            "\u{00A0}user@example.com\u{3000}", "codex:workspace:ws-1:user:u-2", "İstanbul@example.com",
            String(repeating: "A", count: 300),
        ]
        for id in identities {
            let got = labeler.handle(namespace: "codex", identity: id)
            let expected = BeforeReference.handle(salt: salt, namespace: "codex", identity: id)
            #expect(got == expected)
            #expect(AccountLabel.isValidHandle(got))
        }
        for bad in ["", "acct_", "acct_ABC", "acct_0189", "acct_é", "other_abc", "acct_a\u{0301}"] {
            #expect(!AccountLabel.isValidHandle(bad))
        }
        let paths = [
            "", "?", "??", "/api/coderouter/accounts", "/api/coderouter/accounts/", "/api/coderouter/accounts/123",
            "/api/coderouter/accounts?foo=bar", "/api/coderouter/accounts2", "/api/coderouter/claude-upstream",
            "/api/coderouter/claude-upstream/abc?x=1", "/api/coderouter/claude-upstream2", "/api/coderouter/status",
            "?/api/coderouter/accounts", "??/api/coderouter/accounts", "?\u{0301}/api/coderouter/accounts",
            "/api/coderouter/accounts?\u{0301}x=1",
        ]
        for path in paths {
            #expect(AccountJSONRedactor.isAccountEndpoint(path) == BeforeReference.isAccountEndpoint(path))
        }
        let raw = CodexAccountIdentity(workspaceID: " ws:1%2 ", userID: " u%3:4 ")
        #expect(raw.identity == "codex:workspace:ws%3A1%252:user:u%253%3A4")
        let clean = CodexAccountIdentity(workspaceID: "ws-1", userID: "u-2")
        #expect(clean.identity == "codex:workspace:ws-1:user:u-2")

        // JSON redaction end-to-end check
        let payload: [String: Any] = [
            "accounts": [[
                "id": "row-1", "provider": "codex", "label": "alice@example.com",
                "providerAccountId": "ws-1", "providerUserId": "u-2", "state": "active",
            ]],
            "alice@example.com": "contact bob@corp.io",
        ]
        let rawData = try JSONSerialization.data(withJSONObject: payload)
        let redacted = AccountJSONRedactor(labeler: labeler, accountRows: true).redact(rawData)
        let decoded = try #require(JSONSerialization.jsonObject(with: redacted) as? [String: Any])
        let expectedKey = BeforeReference.handle(salt: salt, namespace: "json-key", identity: "alice@example.com")
        #expect(decoded[expectedKey] as? String == "contact b…@c…")
        let rows = try #require(decoded["accounts"] as? [[String: Any]])
        #expect(rows[0]["label"] as? String == "a…@e…")
        #expect(rows[0]["providerAccountId"] == nil)
        #expect(rows[0]["providerUserId"] == nil)
    }

    @Test func jwtAndBase64URLParity() {
        let utf8 = CodeRouterUTF8Scanner()
        let codec = CodeRouterCodecScanner()
        let edgeCases = [
            "", "A", "AA", "AAA", "AAAA", "AB", "AB=", "AB==", "ABC", "ABC=", "A===", "AA==AA==",
            "e30", "eyJ-X2EiOjF9", "++++", "////", "----", "____", "AA\nAA", "AA AA", "éééé",
        ]
        for sample in edgeCases {
            let got = utf8.withUTF8Bytes(sample) { codec.decodeBase64URL($0, start: 0, end: $0.count) }
            #expect(got == BeforeReference.decodeBase64URL(sample))
        }
        var rng = XorShift64()
        for i in 0..<200 {
            let raw = Data((0..<Int(rng.next() % 48)).map { _ in UInt8(rng.next() & 0xFF) })
            let b64url = raw.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let got = utf8.withUTF8Bytes(b64url) { codec.decodeBase64URL($0, start: 0, end: $0.count) }
            #expect(got == raw)
            let json = "{\"email\":\"user\(i)@example.com\",\"exp\":\(1700000000 + i),\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"ws-\(i)\",\"chatgpt_user_id\":\"u-\(i)\"}}"
            let p64 = Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let claims = JWTClaims(token: "hdr.\(p64).sig")
            #expect(claims?.email == "user\(i)@example.com")
            let codexID = CodexAccountIdentity(idToken: claims, accessToken: claims, accountIDField: nil)
            #expect(codexID.identity == "codex:workspace:ws-\(i):user:u-\(i)")
        }
        #expect(JWTClaims(token: "a.e30.\u{0301}") == nil)
        #expect(JWTClaims(token: "a.e30.é") != nil)
        #expect(JWTClaims(token: "a.b.c.d") == nil)
    }

    @Test func miniTOMLAndProviderConfigParity() {
        let keyPaths = [
            "", " ", "a", "a.b.c", " a . b . c ", "a.\"b.c\".d", "a.'b.c'.d", "a.\" b \".c",
            "a..b", "a.\"\"", "\"\"", "projects.\"/Users/cmux/Projects/a.b\"", "\u{00A0}a.b\u{00A0}",
        ]
        for kp in keyPaths { #expect(MiniTOML.keyPath(kp) == BeforeReference.keyPath(kp)) }

        let doc = """
        # Comment
        model_provider = "custom_gateway"
        profile = 'work'
        flag_t = true # inline comment
        flag_f = false
        arr = [1, [2, "a]b"], 'c[d']

        [profiles.work]
        model_provider = "corp"

        [model_providers.corp]
        name = "Corp \\"Proxy\\" \\\\ v2"
        requires_openai_auth = false
        env_key = "CORP_KEY"
        auth = { command = ["auth", "run"], nested = { ok = true, label = "hi, there" } }

        [[ignored_array]]
        foo = "bar"

        [projects."/Users/dev/a.b"]
        trust_level = "trusted"
        multi = \"\"\"hello\"\"\"
        """
        let parsed = MiniTOML(doc)
        #expect(parsed.string(["model_provider"]) == "custom_gateway")
        #expect(parsed.string(["profile"]) == "work")
        #expect(parsed.bool(["flag_t"]) == true)
        #expect(parsed.bool(["flag_f"]) == false)
        #expect(parsed.string(["model_providers", "corp", "name"]) == "Corp \"Proxy\" \\ v2")
        #expect(parsed.bool(["model_providers", "corp", "auth", "nested", "ok"]) == true)
        #expect(parsed.string(["model_providers", "corp", "auth", "nested", "label"]) == "hi, there")
        #expect(parsed.string(["projects", "/Users/dev/a.b", "trust_level"]) == "trusted")
        #expect(parsed.has(["projects", "/Users/dev/a.b", "multi"]))
        #expect(parsed.hasTable(["model_providers", "corp", "auth", "nested"]))
        #expect(CodexProviderConfig(text: doc).auth { _ in "set" } == .configured(name: "Corp \"Proxy\" \\ v2", envKey: nil))

        let unicodeDoc = "a.b.c = true\r\n[t]\r\nx = \"e\\u0301\"\u{2028}y = \"a\\\u{0301}b\"\u{0085}z = 'raw\\n'\n"
        let uParsed = MiniTOML(unicodeDoc)
        #expect(uParsed.bool(["a", "b", "c"]) == true)
        #expect(uParsed.string(["t", "z"]) == "raw\\n")
        #expect(uParsed.hasTable(["a", "b"]))
    }

    @Test func credentialsAndConfigScannersAndPathSegmentParity() {
        let secrets = [
            "", "   \t\r\n  ", "sk-ant-oat01-validtoken1234567890",
            "sk-ant-oat01-\n  abc\t def\r\n\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}xyz",
            "token\u{00A0}with\u{3000}unicode", "pure-unicode-café-token",
        ]
        for s in secrets { #expect(CredentialResolver.withoutWhitespace(s) == BeforeReference.withoutWhitespace(s)) }

        #expect(!CredentialResolver.looksLikeKey(String(repeating: "a", count: 15)))
        #expect(CredentialResolver.looksLikeKey(String(repeating: "a", count: 16)))
        #expect(CredentialResolver.looksLikeKey(String(repeating: "a", count: 4096)))
        #expect(!CredentialResolver.looksLikeKey(String(repeating: "a", count: 4097)))
        #expect(!CredentialResolver.looksLikeKey("has space 1234567890"))
        #expect(!CredentialResolver.looksLikeKey("has_café_1234567890"))

        let ini = "[default]\n[profile work]\n[sso-session corp]\n[services s]\n[profile   stage ]\r\n[dev]\u{2028}  \u{00A0}[profile nbsp]\n"
        #expect(ProviderDetector.iniProfiles(ini) == BeforeReference.iniProfiles(ini))

        let lineScanner = ConfigLineScanner()
        let keyringCases = [
            "", "cli_auth_credentials_store = \"keyring\"", "cli_auth_credentials_store = 'auto'",
            "cli_auth_credentials_store = file", "cli_auth_credentials_store == keyring",
            "=cli_auth_credentials_store = keyring", "cli_auth_credentials_store=",
        ]
        for kc in keyringCases { #expect(lineScanner.codexUsesKeyring(kc) == BeforeReference.codexUsesKeyring(kc)) }

        for v: String? in [nil, "", " ", "0", " 0 ", "1", "true", "false", "FALSE", "FaLsE", " false \n", "falsehood", "\u{00A0}false\u{00A0}"] {
            let trimmed = v?.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = (trimmed?.isEmpty == false) && trimmed != "0" && trimmed?.lowercased() != "false"
            #expect(ProviderDetector.truthy(v) == expected)
        }

        for b in UInt8(0)..<128 {
            let s = "id" + String(UnicodeScalar(b)) + "x"
            #expect((try? CodeRouterClient.pathSegment(s)) == BeforeReference.pathSegment(s))
        }
        for edge in ["", ".", "..", "550e8400-e29b-41d4-a716-446655440000", "abc/def", "abc?x=1", "abc#f", "café"] {
            #expect((try? CodeRouterClient.pathSegment(edge)) == BeforeReference.pathSegment(edge))
        }
    }
}
