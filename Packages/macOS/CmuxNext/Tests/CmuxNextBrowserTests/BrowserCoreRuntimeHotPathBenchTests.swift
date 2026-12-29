@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore
import CryptoKit
import Foundation
import Testing

/// Shared fixtures and interleaved 5-round BEFORE -> AFTER benchmarks for
/// `CmuxNextBrowserCore` runtime hot paths (Wave 18D).
nonisolated struct BrowserCoreBenchFixtures: Sendable {
    init() {}

    static func sampleGmailAtomFeed(entryCount: Int) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<feed version=\"0.3\" xmlns=\"http://purl.org/atom/ns#\">\n"
        xml += "<title>Gmail - Inbox for alice.dev@example.com</title>\n"
        xml += "<tagline>New messages in your Gmail Inbox</tagline>\n"
        xml += "<fullcount>\(entryCount)</fullcount>\n"
        for i in 0..<entryCount {
            xml += "<entry>\n"
            xml += "<title>Verification &amp; Sign-in Code #\(i)</title>\n"
            xml += "<summary>Enter code \(400_000 + i) to sign in to Example &quot;Workspace&quot;.</summary>\n"
            xml += "<link rel=\"alternate\" href=\"https://mail.google.com/mail?id=\(i)\" type=\"text/html\"/>\n"
            xml += "<modified>2026-12-25T10:\(String(format: "%02d", i % 60)):15Z</modified>\n"
            xml += "<issued>2026-12-25T10:\(String(format: "%02d", i % 60)):15Z</issued>\n"
            xml += "<id>tag:gmail.google.com,2004:msg-\(i)</id>\n"
            xml += "<author><name>Example Security</name><email>no-reply@example.com</email></author>\n"
            xml += "</entry>\n"
        }
        xml += "</feed>\n"
        return Data(xml.utf8)
    }

    static func sampleMailHeaders(verdict: String, extraKB: Int) -> String {
        var h = "Delivered-To: you@example.com\n"
        h += "Received: by 2002:a05:6000:1 with SMTP id abc; Fri, 25 Dec 2026 10:00:00 -0800\n"
        h += "Authentication-Results: mx.example.net;\n \(verdict)\n"
        h += "From: GitHub <noreply@github.com>\n"
        h += "Subject: [GitHub] Please verify your device\n"
        let fillerLine = "X-Trace-Hop: server-edge-01.internal.net; id=0123456789abcdef0123456789abcdef; ts=1798192800\n"
        let targetBytes = extraKB * 1024
        while h.utf8.count < targetBytes { h += fillerLine }
        return h
    }

    static func sampleCertificateDER() -> Data {
        func tlv(tag: UInt8, content: [UInt8]) -> [UInt8] {
            var out: [UInt8] = [tag]
            let len = content.count
            if len < 0x80 { out.append(UInt8(len)) }
            else if len < 0x100 { out.append(0x81); out.append(UInt8(len)) }
            else { out.append(0x82); out.append(UInt8((len >> 8) & 0xFF)); out.append(UInt8(len & 0xFF)) }
            out.append(contentsOf: content)
            return out
        }
        let version = tlv(tag: 0xA0, content: tlv(tag: 0x02, content: [0x02]))
        let serial = tlv(tag: 0x02, content: [0x01, 0xAB, 0xCD, 0xEF, 0x12, 0x34, 0x56, 0x78])
        let sha256RSAOID = tlv(tag: 0x06, content: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        let algID = tlv(tag: 0x30, content: sha256RSAOID + [0x05, 0x00])
        let issuerAttr = tlv(tag: 0x30, content: tlv(tag: 0x06, content: [0x55, 0x04, 0x0A]) + tlv(tag: 0x0C, content: Array("Example CA".utf8)))
        let issuer = tlv(tag: 0x30, content: tlv(tag: 0x31, content: issuerAttr))
        let validity = tlv(
            tag: 0x30,
            content: tlv(tag: 0x17, content: Array("260101000000Z".utf8)) + tlv(tag: 0x17, content: Array("271231235959Z".utf8))
        )
        let subjectAttr = tlv(tag: 0x30, content: tlv(tag: 0x06, content: [0x55, 0x04, 0x03]) + tlv(tag: 0x0C, content: Array("example.com".utf8)))
        let subject = tlv(tag: 0x30, content: tlv(tag: 0x31, content: subjectAttr))
        let spkiAlg = tlv(tag: 0x30, content: tlv(tag: 0x06, content: [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]))
        let spki = tlv(tag: 0x30, content: spkiAlg + tlv(tag: 0x03, content: [0x00, 0x04, 0x11, 0x22, 0x33]))
        let sanSeq = tlv(
            tag: 0x30,
            content: tlv(tag: 0x82, content: Array("example.com".utf8)) + tlv(tag: 0x82, content: Array("www.example.com".utf8))
        )
        let sanExt = tlv(tag: 0x30, content: tlv(tag: 0x06, content: [0x55, 0x1D, 0x11]) + tlv(tag: 0x04, content: sanSeq))
        let extensions = tlv(tag: 0xA3, content: tlv(tag: 0x30, content: sanExt))
        let tbs = tlv(tag: 0x30, content: version + serial + algID + issuer + validity + subject + spki + extensions)
        let sigValue = tlv(tag: 0x03, content: [0x00, 0xAA, 0xBB, 0xCC, 0xDD])
        return Data(tlv(tag: 0x30, content: tbs + algID + sigValue))
    }
}

@Suite struct BrowserCoreRuntimeHotPathBenchTests {
    @Test func interleavedBeforeAfterBenchmarks() throws {
        guard ProcessInfo.processInfo.environment["CMUX_RUN_BROWSER_CORE_BENCH"] == "1" else { return }
        let clock = ContinuousClock()

        func measureInterleaved(name: String, rounds: Int = 5, before: () -> Int, after: () -> Int) {
            _ = before()
            _ = after()
            var beforeTimes: [Double] = []
            var afterTimes: [Double] = []
            for round in 0..<rounds {
                if round % 2 == 0 {
                    let t0 = clock.now; let bVal = before(); let bMs = durationMs(t0.duration(to: clock.now))
                    let t1 = clock.now; let aVal = after(); let aMs = durationMs(t1.duration(to: clock.now))
                    #expect(aVal == bVal, "Benchmark parity mismatch for \(name): \(aVal) vs \(bVal)")
                    beforeTimes.append(bMs); afterTimes.append(aMs)
                } else {
                    let t1 = clock.now; let aVal = after(); let aMs = durationMs(t1.duration(to: clock.now))
                    let t0 = clock.now; let bVal = before(); let bMs = durationMs(t0.duration(to: clock.now))
                    #expect(aVal == bVal, "Benchmark parity mismatch for \(name): \(aVal) vs \(bVal)")
                    beforeTimes.append(bMs); afterTimes.append(aMs)
                }
            }
            let bMed = median(beforeTimes)
            let aMed = median(afterTimes)
            let speedup = bMed / max(aMed, 1e-9)
            let label = name.padding(toLength: 44, withPad: " ", startingAt: 0)
            print("BENCH | \(label) | BEFORE=\(String(format: "%8.3f", bMed)) ms | AFTER=\(String(format: "%8.3f", aMed)) ms | SPEEDUP=\(String(format: "%6.2f", speedup))x")
        }

        var blocklist = ["example.com/private", "youtube.com/watch?v=abc", ".exact.corp.net"]
        var allowlist = ["docs.example.com", "example.com/private/public"]
        for i in 0..<497 { blocklist.append("service-\(i).blocked.example.org/api") }
        for i in 0..<198 { allowlist.append("ok.service-\(i).blocked.example.org/api/health") }
        let urlFilter = BrowserURLFilter(blocklist: blocklist, allowlist: allowlist)
        let benchURLs: [URL] = (0..<1_000).compactMap { i in
            switch i % 4 {
            case 0: URL(string: "https://sub.service-\(i % 497).blocked.example.org/api/v2/items")
            case 1: URL(string: "https://ok.service-\(i % 198).blocked.example.org/api/health/live")
            case 2: URL(string: "https://unblocked-site-\(i).dev/docs/getting-started")
            default: URL(string: "https://www.youtube.com/watch?v=abc&t=\(i)")
            }
        }
        measureInterleaved(
            name: "BrowserURLFilter.blocks (700 rules x 1k)",
            before: { benchURLs.reduce(0) { $0 + (urlFilter.blocksSlowPath($1) ? 1 : 0) } },
            after: { benchURLs.reduce(0) { $0 + (urlFilter.blocks($1) ? 1 : 0) } }
        )

        let parser = VerificationMessageParser()
        let noLinkEmails: [VerificationEmail] = (0..<50).map { i in
            VerificationEmail(
                id: "nl-\(i)", senderAddress: "noreply@github.com", senderAuthenticated: true,
                subject: "Your GitHub verification code",
                body: "Hi there,\n\nSomeone requested a sign-in from San Francisco, CA (zip code 94107).\nYour order reference #88492011 and copyright 2026 are unrelated.\nPlease enter the following one-time verification code to continue:\n\n  \(400_000 + i)\n\nThis code expires in 10 minutes.\n@github.com #\(400_000 + i)",
                links: [], receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
        measureInterleaved(
            name: "VerificationMessageParser (50 no-link)",
            before: { noLinkEmails.reduce(0) { $0 + parser.parseSlowPath($1).codes.count } },
            after: { noLinkEmails.reduce(0) { $0 + parser.parse($1).codes.count } }
        )

        let linkEmails: [VerificationEmail] = (0..<50).map { i in
            VerificationEmail(
                id: "lk-\(i)", senderAddress: "noreply@linear.app", senderAuthenticated: true,
                subject: "Sign in to Linear",
                body: "Click the button below to verify your email address:\nhttps://linear.app/auth/verify?token=tok_\(i)_abcdef123456\nOr enter verification code: K7Q-\(100 + i)",
                links: [], receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
        measureInterleaved(
            name: "VerificationMessageParser (50 https-link)",
            before: { linkEmails.reduce(0) { let m = parser.parseSlowPath($1); return $0 + m.codes.count + m.links.count } },
            after: { linkEmails.reduce(0) { let m = parser.parse($1); return $0 + m.codes.count + m.links.count } }
        )

        let atomData = BrowserCoreBenchFixtures.sampleGmailAtomFeed(entryCount: 20)
        measureInterleaved(
            name: "GmailInboxFeed.parse (20 entries x 40)",
            before: {
                var acc = 0
                for _ in 0..<40 { acc += GmailInboxFeed.parseSlowPath(atomData)?.entries.count ?? 0 }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<40 { acc += GmailInboxFeed.parse(atomData)?.entries.count ?? 0 }
                return acc
            }
        )

        let headers16K = BrowserCoreBenchFixtures.sampleMailHeaders(verdict: "dkim=pass header.d=mail.github.com header.s=pf2026;\n spf=pass", extraKB: 16)
        measureInterleaved(
            name: "MailAppSource.authenticated (16KiB x 400)",
            before: {
                var acc = 0
                for _ in 0..<400 where MailAppVerificationSource.authenticatedSlowPath(headers: headers16K, fromDomain: "github.com") == true { acc += 1 }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<400 where MailAppVerificationSource.authenticated(headers: headers16K, fromDomain: "github.com") == true { acc += 1 }
                return acc
            }
        )

        let cookieDates = (0..<2_000).map { Date(timeIntervalSince1970: 1_750_000_000 + Double($0 * 86_400)) }
        measureInterleaved(
            name: "BrowserCookie.httpDate (2k cookies)",
            before: { cookieDates.reduce(0) { $0 &+ BrowserCookie.httpDateSlowPath($1).utf8.count } },
            after: { cookieDates.reduce(0) { $0 &+ BrowserCookie.httpDate($1).utf8.count } }
        )

        let utcData = Data("261225102030Z".utf8)
        let genData = Data("20350115080000Z".utf8)
        let utcEl = DERElement(tag: 0x17, encoded: utcData, content: utcData)
        let genEl = DERElement(tag: 0x18, encoded: genData, content: genData)
        let oidData = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        let oidEl = DERElement(tag: 0x06, encoded: oidData, content: oidData)
        let digest = SHA256.hash(data: BrowserCoreBenchFixtures.sampleCertificateDER())
        measureInterleaved(
            name: "DERElement date+OID + cert hex (2k)",
            before: {
                var acc = 0
                for _ in 0..<2_000 {
                    acc &+= (utcEl.dateSlowPath != nil ? 1 : 0) + (genEl.dateSlowPath != nil ? 1 : 0)
                    acc &+= oidEl.objectIdentifierSlowPath?.utf8.count ?? 0
                    acc &+= digest.map { String(format: "%02x", $0) }.joined().utf8.count
                }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<2_000 {
                    acc &+= (utcEl.date != nil ? 1 : 0) + (genEl.date != nil ? 1 : 0)
                    acc &+= oidEl.objectIdentifier?.utf8.count ?? 0
                    acc &+= PageInfoCertificate.hex(digest).utf8.count
                }
                return acc
            }
        )
    }

    private func durationMs(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    private func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        return s[s.count / 2]
    }
}
