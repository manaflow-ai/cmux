@testable import CmuxNextBrowserImport
import Foundation
import Testing

@Suite struct BrowserImportRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
    }

    private struct ReferenceFilter {
        let domains: [String]
        init(_ raw: [String]) {
            var seen = Set<String>()
            domains = raw.compactMap(Self.host).filter { seen.insert($0).inserted }
        }
        func keeps(_ cookie: ImportedCookie) -> Bool {
            guard !domains.isEmpty else { return true }
            if let partitionSite = cookie.partitionTopLevelSite {
                guard let topHost = Self.host(partitionSite) else { return false }
                return domains.contains { d in
                    topHost == d || topHost.hasSuffix("." + d) || d.hasSuffix("." + topHost)
                }
            }
            let host = cookie.host.lowercased()
            let isDomainCookie = cookie.domain.hasPrefix(".")
            return domains.contains { d in
                host == d || host.hasSuffix("." + d) || (isDomainCookie && d.hasSuffix("." + host))
            }
        }
        static func host(_ raw: String) -> String? {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !text.isEmpty else { return nil }
            if text.contains("://"), let host = URL(string: text)?.host() { text = host }
            if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
            if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
            while text.hasPrefix(".") { text.removeFirst() }
            if text.hasPrefix("*.") { text.removeFirst(2) }
            return text.isEmpty ? nil : text
        }
    }

    private func referenceWebForm(_ text: String) -> (url: String, realm: String)? {
        guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let encoded = components.encodedHost?.lowercased(), !encoded.isEmpty
        else { return nil }
        let host = encoded.contains(":") && !encoded.hasPrefix("[") ? "[\(encoded)]" : encoded
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        return (url.absoluteString, "\(scheme)://\(host)\(port)/")
    }

    @Test func cookieDomainFilterParityAcrossEdgeAndFuzzedCases() {
        let specs = [
            "github.com", "https://App.Linear.app/team", " .Example.COM:8443/path ", "*.stripe.com",
            "..*.sub.org", "*..weird.net", "example.com.", "a..b.io", "https://user:pass@auth.dev:9000/x",
            "https://münchen.de/login", "CAFÉ.example", "  ", "", "://broken", "https:///nohost",
            "http://[::1]:8080/api", "localhost:3000", "foo.bar.baz.qux.co.uk"
        ]
        let ref = ReferenceFilter(specs)
        let fast = CookieDomainFilter(specs)
        #expect(fast.domains == ref.domains)
        #expect(fast == CookieDomainFilter(specs))
        for spec in specs {
            #expect(CookieDomainFilter.host(spec) == ReferenceFilter.host(spec))
        }

        let domains = [
            "github.com", ".github.com", "API.GitHub.COM", ".api.github.com", "notgithub.com",
            "linear.app", ".linear.app", "app.linear.app", "sub.app.linear.app", ".app.linear.app",
            "example.com", ".example.com", "EXAMPLE.COM.", ".example.com.", ".", "..example.com", "",
            "münchen.de", ".münchen.de", "café.example", ".cafe\u{0301}.example", "qux.co.uk", ".qux.co.uk"
        ]
        let partitions: [String?] = [
            nil, "https://github.com", "https://API.GitHub.COM:443/x", "http://linear.app",
            "https://app.linear.app/foo?a=1", "https://example.com/a b", "https://münchen.de",
            "https://unrelated.org", "://bad", "   ", "https://user:pass@auth.dev/p", "https://example.com."
        ]
        for dom in domains {
            for part in partitions {
                let cookie = ImportedCookie(name: "s", value: "v", domain: dom, partitionTopLevelSite: part)
                #expect(fast.keeps(cookie) == ref.keeps(cookie))
            }
        }

        let asciiSpecs = (0..<60).map { "app\($0).svc\($0 % 10).example\($0 % 7).com" } + ["github.com", "trailing."]
        let refASCII = ReferenceFilter(asciiSpecs)
        let fastASCII = CookieDomainFilter(asciiSpecs)
        for i in 0..<1_000 {
            let lead = (i % 2 == 0) ? "." : ""
            let d: String = switch i % 5 {
            case 0: "\(lead)APP\(i % 60).Svc\(i % 10).Example\(i % 7).COM"
            case 1: "\(lead)svc\(i % 10).example\(i % 7).com"
            case 2: "\(lead)sub.app\(i % 60).svc\(i % 10).example\(i % 7).com"
            case 3: "\(lead)miss\(i).other.org"
            default: (i % 10 == 4) ? "." : "\(lead)github.com"
            }
            let part: String? = (i % 7 == 0) ? "https://Svc\(i % 10).Example\(i % 7).com:443/path" : nil
            let cookie = ImportedCookie(name: "k", value: "v", domain: d, partitionTopLevelSite: part)
            #expect(fastASCII.keeps(cookie) == refASCII.keeps(cookie))
        }
    }

    @Test func safariBinaryCookiesZeroCopyParseAndMalformedChecks() throws {
        func appendBE32(_ out: inout [UInt8], _ v: UInt32) {
            out.append(contentsOf: [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
                                    UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        func appendLE32(_ out: inout [UInt8], _ v: UInt32) {
            out.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF),
                                    UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        var rec = [UInt8](repeating: 0, count: 56)
        let domOff = UInt32(rec.count); rec.append(contentsOf: ".github.com".utf8); rec.append(0)
        let nameOff = UInt32(rec.count); rec.append(contentsOf: "sid".utf8); rec.append(0)
        let pathOff = UInt32(rec.count); rec.append(contentsOf: "/".utf8); rec.append(0)
        let valOff = UInt32(rec.count); rec.append(contentsOf: "val_é_123".utf8); rec.append(0)
        func putLE32(_ at: Int, _ val: UInt32) {
            rec[at] = UInt8(val & 0xFF); rec[at + 1] = UInt8((val >> 8) & 0xFF)
            rec[at + 2] = UInt8((val >> 16) & 0xFF); rec[at + 3] = UInt8((val >> 24) & 0xFF)
        }
        func putLEDouble(_ at: Int, _ val: Double) {
            let bits = val.bitPattern
            for i in 0..<8 { rec[at + i] = UInt8((bits >> (i * 8)) & 0xFF) }
        }
        putLE32(0, UInt32(rec.count)); putLE32(8, 5)
        putLE32(16, domOff); putLE32(20, nameOff); putLE32(24, pathOff); putLE32(28, valOff)
        putLEDouble(40, 900_000_000); putLEDouble(48, 700_000_000)

        var expiredRec = rec
        let expBits = Double(600_000_000).bitPattern
        for i in 0..<8 { expiredRec[40 + i] = UInt8((expBits >> (i * 8)) & 0xFF) }

        var page: [UInt8] = []
        appendBE32(&page, 0x0000_0100)
        appendLE32(&page, 2)
        appendLE32(&page, 20)
        appendLE32(&page, UInt32(20 + rec.count))
        appendLE32(&page, 0)
        page.append(contentsOf: rec)
        page.append(contentsOf: expiredRec)

        var file: [UInt8] = Array("cook".utf8)
        appendBE32(&file, 1)
        appendBE32(&file, UInt32(page.count))
        file.append(contentsOf: page)

        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let parsed = try SafariBinaryCookies().parse(Data(file), now: now)
        #expect(parsed.expired == 1)
        #expect(parsed.cookies.count == 1)
        #expect(parsed.cookies[0].domain == ".github.com")
        #expect(parsed.cookies[0].name == "sid")
        #expect(parsed.cookies[0].value == "val_é_123")
        #expect(parsed.cookies[0].secure)
        #expect(parsed.cookies[0].httpOnly)

        #expect(throws: CookieImportError.malformed("binarycookies magic")) {
            try SafariBinaryCookies().parse(Data("nope".utf8), now: now)
        }
        #expect(throws: CookieImportError.malformed("page 0")) {
            try SafariBinaryCookies().parse(Data(file.dropLast(5)), now: now)
        }
    }

    @Test func passwordCSVWebFormAndReaderParity() throws {
        var rng = SplitMix64(state: 0x23D_BEEF_1234)
        let schemes = ["https", "http", "HTTPS", "Http", "ftp", "about"]
        let hosts = ["example.com", "Sub.GitHub.COM", "localhost", "127.0.0.1", "münchen.de", "[::1]", "a..b", ""]
        let ports = ["", ":80", ":443", ":8080", ":080", ":0", ":99999", ":"]
        let paths = ["", "/", "/login", "/a/b_c-1.html", "/a b", "/a%20b", "/a:b@c", "/%ZZ"]
        let tails = ["", "?a=1&b=2", "?next=%2Fhome#top", "#frag", "#a#b", "?bad=%ZZ", " "]
        for _ in 0..<1_200 {
            let u = schemes[rng.int(schemes.count)] + "://"
                + (rng.int(12) == 0 ? "user:pw@" : "")
                + hosts[rng.int(hosts.count)]
                + ports[rng.int(ports.count)]
                + paths[rng.int(paths.count)]
                + tails[rng.int(tails.count)]
            let fast = PasswordCSVReader.webForm(u)
            let ref = referenceWebForm(u)
            #expect(fast?.url == ref?.url)
            #expect(fast?.realm == ref?.realm)
        }

        let csv = [
            "\u{FEFF}name,url,username,password,httpRealm,email",
            "GitHub,https://github.com/login,alice,\"k\"\"ey,1\",,alice@example.com",
            "Linear,  https://App.Linear.app:443/signin?next=%2F  , ,secret2,,bob@linear.app",
            "Dup,https://github.com/other,alice,secret_dup,,",
            "EmptyPw,https://empty.com,carol,,,",
            "HTTPAuth,https://auth.com,dave,pw,BasicRealm,",
            "NonWeb,ftp://files.example.com,eve,pw,,",
            "",
            "Quoted,\"https://sub.example.org:8443/path#frag\",\"u\"\"ser\",pw_quoted,,"
        ].joined(separator: "\r\n")
        let result = try Data(csv.utf8).withUnsafeBytes { try PasswordCSVReader().read($0) }
        #expect(result.logins.count == 3)
        #expect(result.skipped.empty == 1)
        #expect(result.skipped.duplicate == 1)
        #expect(result.skipped.notWebForm == 2)
        #expect(result.logins[0].signonRealm == "https://github.com/")
        #expect(result.logins[0].password.matches(SecretBytes(copying: Array("k\"ey,1".utf8))))
        #expect(result.logins[1].username == "bob@linear.app")
        #expect(result.logins[1].signonRealm == "https://app.linear.app/")
        #expect(result.logins[2].username == "u\"ser")
        #expect(result.logins[2].signonRealm == "https://sub.example.org:8443/")

        let headerBytes = Data("Label,User,Secret\nRow1,alice,pw1\nWWW.Example.com,bob,pw2\n\nRow3,carol,pw3\n".utf8)
        let header = headerBytes.withUnsafeBytes { PasswordCSVHeader.read($0) }
        #expect(header == PasswordCSVHeader(names: ["Label", "User", "Secret"], rows: 3))
    }

    @Test func chromiumCookieCryptoSessionAndSameSiteAndUTF8Parity() throws {
        let crypto = ChromiumCookieCrypto(safeStoragePassword: Data("test-storage-key".utf8))
        let session = crypto.makeDecryptSession()
        for version in [23, 24] {
            for host in [".github.com", ".github.com", "api.linear.app", "münchen.de"] {
                let value = "tok_\(version)_\(host)_日本語"
                let encrypted = try crypto.encrypt(value, hostKey: host, databaseVersion: version)
                #expect(try crypto.decrypt(encrypted, hostKey: host, databaseVersion: version) == value)
                #expect(try session.decrypt(encrypted, hostKey: host, databaseVersion: version) == value)
                if version >= 24 {
                    #expect(throws: ChromiumCookieCrypto.Failure.hostMismatch) {
                        try session.decrypt(encrypted, hostKey: "wrong.example", databaseVersion: 24)
                    }
                }
            }
        }
        #expect(throws: ChromiumCookieCrypto.Failure.unknownPrefix) {
            try session.decrypt(Data("v11xxxx".utf8), hostKey: "a", databaseVersion: 24)
        }
        var corruptedV23 = try crypto.encrypt("x", hostKey: "a", databaseVersion: 23)
        corruptedV23[corruptedV23.count - 1] ^= 0xFF
        #expect(throws: ChromiumCookieCrypto.Failure.notUTF8) {
            try crypto.decrypt(corruptedV23, hostKey: "a", databaseVersion: 23)
        }
        #expect(throws: ChromiumCookieCrypto.Failure.notUTF8) {
            try session.decrypt(corruptedV23, hostKey: "a", databaseVersion: 23)
        }
        #expect(throws: ChromiumCookieCrypto.Failure.hostMismatch) {
            try crypto.decrypt(Data("v10short".utf8), hostKey: "a", databaseVersion: 24)
        }
        #expect(throws: ChromiumCookieCrypto.Failure.hostMismatch) {
            try session.decrypt(Data("v10short".utf8), hostKey: "a", databaseVersion: 24)
        }

        let hosts = [".example.com", "example.com", "API.Sub.Example.COM", "notexample.com", ".münchen.de"]
        let sites = ["https://example.com", "http://example.com", "https://Example.COM:443/p", "https://other.org", "https://münchen.de", "bad"]
        for h in hosts {
            for s in sites {
                for sec in [false, true] {
                    let cleanHost = h.hasPrefix(".") ? String(h.dropFirst()).lowercased() : h.lowercased()
                    let topURL = URL(string: s)
                    let topScheme = topURL?.scheme?.lowercased() ?? ""
                    let topHost = topURL?.host?.lowercased() ?? ""
                    let expected = !topHost.isEmpty && topScheme == (sec ? "https" : "http")
                        && (cleanHost == topHost || cleanHost.hasSuffix("." + topHost))
                    #expect(ChromiumCookieReader.isSchemefulSameSite(host: h, isSecure: sec, partitionSite: s) == expected)
                }
            }
        }

        let validSamples: [[UInt8]] = [[], Array("abc".utf8), Array(String(repeating: "A", count: 40).utf8), Array("prefix_12345678_世界_🌍".utf8)]
        let invalidSamples: [[UInt8]] = [[0xFF], [0xC0, 0xAF], [0xED, 0xA0, 0x80], Array("prefix_12345678".utf8) + [0xFE]]
        for s in validSamples { #expect(s.withUnsafeBytes { $0.isValidUTF8 }) }
        for s in invalidSamples { #expect(!s.withUnsafeBytes { $0.isValidUTF8 }) }
    }

    #if !CMUX_NO_PASSWORD_IMPORT
    @Test func nssDERAndChromiumPasswordCryptoParity() throws {
        func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            var out = [tag]
            if body.count < 0x80 { out.append(UInt8(body.count)) }
            else { out.append(0x81); out.append(UInt8(body.count)) }
            out.append(contentsOf: body)
            return out
        }
        let oidPBES2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]
        let blob = tlv(0x30,
            tlv(0x04, [1, 2, 3, 4])
            + tlv(0x30, tlv(0x06, oidPBES2) + tlv(0x02, [0x00, 0x27, 0x10]))
            + tlv(0x04, [UInt8](repeating: 0xAA, count: 140))
        )
        let der = try NSSDER(blob)
        #expect(try der.child(0, tag: NSSDER.octetString).content == [1, 2, 3, 4])
        #expect(try der.child(1, tag: NSSDER.sequence).child(0, tag: NSSDER.objectIdentifier).oid() == "1.2.840.113549.1.5.13")
        #expect(try der.child(1, tag: NSSDER.sequence).child(1, tag: NSSDER.integer).smallInteger() == 10_000)
        #expect(try der.child(2, tag: NSSDER.octetString).content.count == 140)

        let badSibling = tlv(0x30, tlv(0x04, [1, 2]) + [0x04, 0x10, 0x01])
        #expect(throws: NSSDER.Malformed()) { try NSSDER(badSibling).child(0, tag: NSSDER.octetString) }

        let pwCrypto = ChromiumPasswordCrypto(safeStoragePassword: SecretBytes(copying: Array("pw-key".utf8)))
        let secret = SecretBytes(copying: Array("my-secret-pass-日本語".utf8))
        let sealed = try pwCrypto.encrypt(secret)
        let decrypted = try pwCrypto.decrypt(sealed)
        #expect(decrypted.matches(secret))
        #expect(throws: ChromiumPasswordCrypto.Failure.unknownPrefix) { try pwCrypto.decrypt(Data("v11bad".utf8)) }
    }
    #endif
}
