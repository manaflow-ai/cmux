@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore
import CryptoKit
import Foundation
import Testing

/// Exhaustive 0-mismatch parity tests for `CmuxNextBrowserCore` runtime hot paths (Wave 18D).
@Suite struct BrowserCoreRuntimeHotPathParityTests {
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
        mutating func nextInt(_ upperBound: Int) -> Int {
            Int(next() % UInt64(upperBound))
        }
    }

    @Test func browserURLFilterMatchesSlowPathAcrossComplexPolicies() {
        var blocklist: [String] = [
            "*", "https://*", "http://*", "file://*",
            "example.com", ".exact.example.com",
            "example.com/private", "example.com/private/deep",
            "example.com:8080/api",
            "youtube.com/watch?v=abc", "youtube.com/watch?v=abc&list=xyz",
            "192.168.1.1/admin", "[::1]:8443/internal",
        ]
        var allowlist: [String] = [
            "docs.example.com", ".example.com",
            "example.com/private/public",
            "youtube.com/watch?v=abc&list=xyz&safe=1",
            "192.168.1.1/admin/health", "[::1]:8443/internal/ok",
        ]
        for i in 0..<480 {
            blocklist.append("blocked-\(i).corp.internal/path\(i % 7)")
            if i % 3 == 0 {
                allowlist.append("ok.blocked-\(i).corp.internal/path\(i % 7)/open")
            }
        }
        let filter = BrowserURLFilter(blocklist: blocklist, allowlist: allowlist)

        var urls: [URL] = [
            "about:blank", "cmux://workspace/1", "cmux-page://cmux/newtab",
            "https://example.com/", "https://EXAMPLE.COM./private/x",
            "https://example.com/private/public/index.html",
            "https://example.com/private/deep/secret",
            "https://docs.example.com/guide",
            "https://exact.example.com/a", "https://sub.exact.example.com/a",
            "http://example.com:8080/api/v1", "http://example.com:9090/api/v1",
            "https://www.youtube.com/watch?v=abc&t=10",
            "https://www.youtube.com/watch?v=abc&list=xyz",
            "https://www.youtube.com/watch?v=abc&list=xyz&safe=1",
            "http://192.168.1.1/admin/users", "http://192.168.1.1/admin/health",
            "https://[::1]:8443/internal/a", "https://[::1]:8443/internal/ok/b",
            "file:///Users/test/file.txt", "https://unlisted-site.org/hello",
        ].compactMap(URL.init(string:))

        for i in 0..<300 {
            let prefix = i % 2 == 0 ? "ok." : "sub."
            let tail = i % 5 == 0 ? "/open" : "/closed"
            if let u = URL(string: "https://\(prefix)blocked-\(i).corp.internal/path\(i % 7)\(tail)") {
                urls.append(u)
            }
        }

        var mismatches = 0
        for url in urls where filter.blocks(url) != filter.blocksSlowPath(url) {
            mismatches += 1
        }
        #expect(mismatches == 0)
    }

    @Test func verificationMessageParserHasZeroMismatchesAcrossAdversarialAndFuzzedInputs() {
        let parser = VerificationMessageParser()
        let fixedCases: [(String, String)] = [
            ("482913 is your GitHub code", "Thanks!"),
            ("", "Your verification code is 482913."),
            ("", "Here is your code:\r\n\r\n  482913  \r\nIt expires in 10 minutes."),
            ("", "Google verification code: G-482913 and #G-123456 and AG-654321 and G-123456789"),
            ("", "Prices: $1234 €5678 £9012 ¥3456 #482913 1234.56 1234,56 123 456 789 123-456-789"),
            ("", "Years: code 1899 1900 2026 2099 2100"),
            ("", "Alpha codes: code K7QX2M Q7K-2PL KPD-XMF ABCDEF 12345678 123456789 123456A"),
            ("", "Excluded: zip code 94107\nzipcode 94107\npostal code 94107\npromo code 123456\nbar code 555555\nqr code 666666"),
            ("", "Mixed excluded + real: zip code 94107 and verification code 482913"),
            ("", "Myzipcode 482913\nPasscode 778899\nOne-Time 112233\nOne Time Password 445566\nOTP 998877\nPIN 5432\n2FA 654321"),
            ("", "Votre code de vérification : 4829\nCódigo: 918273\nBestätigung: 615243\nコード: 334455\n验证码 776655\n인증 887766\nкод 990011"),
            ("", "Code is 482913\n\n@GitHub.COM #482913"),
            ("", "Code is 482913\n@shop.example #482913 @pay.example"),
            ("", "Confirm at https://github.com/confirm?t=1 and http://github.com/ignore and example.com/bare"),
            ("", "Line1\u{0085}Your code is 482913\u{2028}Next\u{2029}Done"),
            ("", "\u{00A0}Your code is 482913\u{00A0}"),
        ]

        var mismatches = 0
        for (idx, (subject, body)) in fixedCases.enumerated() {
            let email = VerificationEmail(
                id: "fixed-\(idx)", senderAddress: "noreply@example.com", senderAuthenticated: true,
                subject: subject, body: body, links: [], receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            if parser.parse(email) != parser.parseSlowPath(email) { mismatches += 1 }
        }

        var rng = SplitMix64(seed: 0x18D_BEEF)
        let tokens = [
            "code", "CODE", "codigo", "codice", "kod", "skod", "verif", "verify",
            "one-time", "one time password", "otp", "myotp", "passcode", "pin", "spin", "2fa", "x2fa",
            "zip", "postal", "post", "promo", "discount", "coupon", "gift", "area", "country",
            "tracking", "source", "qr", "bar", "myzip",
            " ", "\t", "  ", "-", ":", ".", ",", "#", "$", "€", "£", "¥", "/", "=", "_", "?", "@", "+",
            "G-", "1234", "1999", "2026", "2100", "482913", "123 456", "123-456", "12345678", "123456789",
            "K7QX2M", "Q7K-2PL", "KPD-XMF", "ABCDEF", "123456A", "a", "Z", "9",
        ]
        for _ in 0..<2_000 {
            let len = 1 + rng.nextInt(10)
            var line = ""
            for _ in 0..<len { line += tokens[rng.nextInt(tokens.count)] }
            if let fastWord = VerificationMessageParserFastPath.hasCodeWordASCII(Substring(line)),
               fastWord != VerificationMessageParser.hasCodeWordSlowPath(line) {
                mismatches += 1
            }
            if VerificationMessageParserFastPath.codes(in: Substring(line)) != VerificationMessageParser.codesSlowPath(in: line) {
                mismatches += 1
            }
            if VerificationMessageParserFastPath.originBoundCode(Substring(line)) != VerificationMessageParser.originBoundCodeSlowPath(line) {
                mismatches += 1
            }
        }

        for i in 0..<500 {
            var body = ""
            let lineCount = 1 + rng.nextInt(6)
            for _ in 0..<lineCount {
                for _ in 0..<(1 + rng.nextInt(6)) { body += tokens[rng.nextInt(tokens.count)] }
                body += rng.nextInt(4) == 0 ? "\r\n" : "\n"
            }
            if i % 5 == 0 { body += "Open https://example.com/verify?t=\(i) now.\n" }
            if i % 7 == 0 { body += "@Example.COM #\(100000 + i)" }
            let email = VerificationEmail(
                id: "fuzz-\(i)", senderAddress: "noreply@example.com", senderAuthenticated: true,
                subject: i % 3 == 0 ? "Your code is \(100000 + i)" : "Hello",
                body: body, links: [], receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            if parser.parse(email) != parser.parseSlowPath(email) { mismatches += 1 }
        }
        #expect(mismatches == 0)
    }

    @Test func gmailInboxFeedMatchesSlowPathAcrossFeedsAndAddresses() {
        let edgeFeeds: [Data] = [
            BrowserCoreBenchFixtures.sampleGmailAtomFeed(entryCount: 20),
            Data("<html><body>Sign in</body></html>".utf8),
            Data("<?xml version=\"1.0\"?><feed><title>Gmail - Inbox for User.Name+tag@Example.COM</title></feed>".utf8),
            Data("<?xml version=\"1.0\"?><feed><!-- comment --><title>Gmail - Inbox for a@b.io</title><entry><id>1</id><title>Hi &amp; &lt;ok&gt; &#39;x&#x21;</title><summary><![CDATA[Code 123456]]></summary><modified>2026-12-25T10:20:30.125-07:00</modified><author><name>N</name><email>x@y.com</email></author></entry></feed>".utf8),
            Data("<?xml version=\"1.0\"?><feed><title>Gmail - Inbox for a@b.io</title><entry><id>1</id><title>Broken".utf8),
            Data("<?xml version=\"1.0\"?><feed><title>No email here</title></feed>".utf8),
        ]

        var mismatches = 0
        for data in edgeFeeds where GmailInboxFeed.parse(data) != GmailInboxFeed.parseSlowPath(data) {
            mismatches += 1
        }

        var rng = SplitMix64(seed: 0x6AA1_1001)
        let addressCases = [
            "Gmail - Inbox for Alice.Smith+1@Example.COM",
            "a@b.cd.e1", "user@foo.com-bar", "user@a.b.c1", "@@foo@bar.co.uk!",
            "no-at-sign.com", "bad@localhost", "first@one.org and second@two.net",
        ]
        for s in addressCases where GmailInboxFeed.address(in: s) != GmailInboxFeed.addressSlowPath(in: s) {
            mismatches += 1
        }
        let addrChars = Array("abcXYZ012._%+-@ !#[]")
        for _ in 0..<1_000 {
            let n = 1 + rng.nextInt(40)
            var s = ""
            s.reserveCapacity(n)
            for _ in 0..<n { s.append(addrChars[rng.nextInt(addrChars.count)]) }
            if GmailInboxFeed.address(in: s) != GmailInboxFeed.addressSlowPath(in: s) { mismatches += 1 }
        }
        #expect(mismatches == 0)
    }

    @Test func mailAppVerificationSourceMatchesSlowPath() {
        let headerSamples: [(String, String)] = [
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=pass header.d=github.com", extraKB: 16), "github.com"),
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=pass header.d=mail.github.com", extraKB: 16), "github.com"),
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=pass header.d=evil.com", extraKB: 16), "github.com"),
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=fail header.d=github.com;\n dkim=pass header.d=github.com", extraKB: 8), "github.com"),
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=pass header.d=github.com;\n dmarc=fail header.from=github.com", extraKB: 8), "github.com"),
            (BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dmarc=pass header.from=sub.github.com", extraKB: 4), "github.com"),
            ("Authentication-Results: mx.example.net;\r\n dkim=pass header.d=github.com\r\nFrom: a@github.com\r\n", "github.com"),
            ("From: a@github.com\nSubject: Hi\n", "github.com"),
            ("AUTHENTICATION-RESULTS: mx;\n\tdkim=pass header.d=GITHUB.COM\nAuthentication-Results: forged; dmarc=fail\n", "github.com"),
        ]
        var mismatches = 0
        for (headers, domain) in headerSamples {
            if MailAppVerificationSource.authenticated(headers: headers, fromDomain: domain)
                != MailAppVerificationSource.authenticatedSlowPath(headers: headers, fromDomain: domain) {
                mismatches += 1
            }
        }
        #expect(mismatches == 0)
    }

    @Test func browserCookieHTTPDateAndHeaderSafeMatchSlowPath() {
        var dates: [Date] = [
            Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: -0.5),
            Date(timeIntervalSince1970: -1.0), Date(timeIntervalSince1970: -86_400.25),
            Date(timeIntervalSince1970: 0.999), Date(timeIntervalSince1970: 951_782_400),
            Date(timeIntervalSince1970: 1_709_164_800), Date(timeIntervalSince1970: 4_107_542_400),
            Date(timeIntervalSince1970: 1_794_850_860), Date(timeIntervalSince1970: -12_219_292_800),
        ]
        var rng = SplitMix64(seed: 0xC00C_1E55)
        for _ in 0..<1_000 {
            let sec = Int64(rng.next() % 10_000_000_000) - 2_000_000_000
            let frac = Double(rng.nextInt(1000)) / 1000.0
            dates.append(Date(timeIntervalSince1970: Double(sec) + frac))
        }

        var mismatches = 0
        for date in dates where BrowserCookie.httpDate(date) != BrowserCookie.httpDateSlowPath(date) {
            mismatches += 1
        }
        for byte in UInt8(0)...UInt8(127) {
            let s = "abc" + String(UnicodeScalar(byte)) + "xyz"
            let expected = !s.unicodeScalars.contains { $0.value == 0x3B || $0.value < 0x20 || $0.value == 0x7F }
            if BrowserCookie.isHeaderSafe(s) != expected { mismatches += 1 }
        }
        #expect(mismatches == 0)
    }

    @Test func derReaderAndCertificateMatchSlowPath() throws {
        let timeCases: [(UInt8, String)] = [
            (0x17, "261225102030Z"), (0x17, "000229000000Z"), (0x17, "491231235959Z"),
            (0x17, "500101000000Z"), (0x17, "991231235959Z"), (0x17, "2612251020Z"),
            (0x17, "261225102030"), (0x17, "261399102030Z"),
            (0x18, "20261225102030Z"), (0x18, "20000229120000Z"), (0x18, "21000228235959Z"),
            (0x18, "19991231235959Z"), (0x18, "badtime"),
        ]
        var mismatches = 0
        for (tag, raw) in timeCases {
            let data = Data(raw.utf8)
            let el = DERElement(tag: tag, encoded: data, content: data)
            if el.date != el.dateSlowPath { mismatches += 1 }
        }

        let oidCases: [[UInt8]] = [
            [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B],
            [0x55, 0x04, 0x03], [0x55, 0x1D, 0x11], [0x2B, 0x65, 0x70],
            [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02],
        ]
        for bytes in oidCases {
            let data = Data(bytes)
            let el = DERElement(tag: 0x06, encoded: data, content: data)
            if el.objectIdentifier != el.objectIdentifierSlowPath { mismatches += 1 }
        }

        let certDER = BrowserCoreBenchFixtures.sampleCertificateDER()
        let cert = try PageInfoCertificate(der: certDER)
        #expect(cert.version == 3)
        #expect(cert.subject.commonName == "example.com")
        #expect(cert.issuer.organization == "Example CA")
        #expect(cert.subjectAlternativeNames == ["example.com", "www.example.com"])
        let expectedSerial = [UInt8]([0x01, 0xAB, 0xCD, 0xEF, 0x12, 0x34, 0x56, 0x78])
            .map { String(format: "%02X", $0) }.joined(separator: ":")
        #expect(cert.serialNumber == expectedSerial)
        let expectedSHA256 = SHA256.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
        #expect(cert.sha256Fingerprint == expectedSHA256)
        #expect(mismatches == 0)
    }
}
