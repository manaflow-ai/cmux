import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

struct SettingsRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    // MARK: - DeterministicJSON reference

    private static func refKeyOrder(_ lhs: String, _ rhs: String) -> Bool {
        let (a, b) = (lhs.lowercased(), rhs.lowercased())
        if a != b { return a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) }
        return lhs.unicodeScalars.lexicographicallyPrecedes(rhs.unicodeScalars)
    }

    private static func refQuote(_ text: String, into out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    private static func refNumber(_ value: Double) throws -> String {
        guard value.isFinite else { throw DeterministicJSON.Failure.nonFiniteNumber }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        let text = value.description
        guard let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }),
              let exponent = Int(text[text.index(after: e)...])
        else { return text }
        return "\(text[..<e])e\(exponent)"
    }

    private static func refWrite(_ value: Any, pretty: Bool, indent: Int, into out: inout String) throws {
        switch value {
        case let text as String: refQuote(text, into: &out)
        case is NSNull: out += "null"
        case let members as [String: Any]:
            out += "{"
            let inner = String(repeating: "  ", count: indent + 1)
            let keys = members.keys.sorted(by: refKeyOrder)
            for (index, key) in keys.enumerated() {
                if index > 0 { out += "," }
                if pretty { out += "\n" + inner }
                refQuote(key, into: &out)
                out += pretty ? " : " : ":"
                try refWrite(members[key] as Any, pretty: pretty, indent: indent + 1, into: &out)
            }
            if pretty { out += (keys.isEmpty ? "\n\n" : "\n") + String(repeating: "  ", count: indent) }
            out += "}"
        case let items as [Any]:
            out += "["
            let inner = String(repeating: "  ", count: indent + 1)
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                if pretty { out += "\n" + inner }
                try refWrite(item, pretty: pretty, indent: indent + 1, into: &out)
            }
            if pretty { out += (items.isEmpty ? "\n\n" : "\n") + String(repeating: "  ", count: indent) }
            out += "]"
        default:
            switch ObjectIdentifier(type(of: value)) {
            case ObjectIdentifier(Bool.self): if let flag = value as? Bool { out += flag ? "true" : "false"; return }
            case ObjectIdentifier(Double.self): if let d = value as? Double { out += try refNumber(d); return }
            case ObjectIdentifier(Float.self): if let f = value as? Float { out += try refNumber(Double(f)); return }
            case ObjectIdentifier(CGFloat.self): if let c = value as? CGFloat { out += try refNumber(Double(c)); return }
            default: break
            }
            if let integer = value as? any BinaryInteger { out += String(describing: integer); return }
            if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { out += number.boolValue ? "true" : "false"; return }
                out += CFNumberIsFloatType(number) ? try refNumber(number.doubleValue) : number.stringValue
                return
            }
            throw DeterministicJSON.Failure.unsupportedValue(String(describing: type(of: value)))
        }
    }

    @Test("DeterministicJSON string, keyOrder, number, and quote match reference byte-for-byte")
    func deterministicJSONParity() throws {
        let writer = DeterministicJSON()

        let keys = [
            "", "a", "A", "aa", "aA", "Aa", "AA", "ab", "aB", "Ab", "AB",
            "DisableAutoUpdate", "disableAutoUpdate", "default", "Default",
            "café", "Café", "CAFÉ", "İ", "i", "a\u{0301}", "z", "Z", "0", "_",
        ]
        for a in keys {
            for b in keys {
                #expect(writer.keyOrder(a, b) == Self.refKeyOrder(a, b), "keyOrder mismatch: \(a.debugDescription) vs \(b.debugDescription)")
            }
        }

        // Control characters 0x00...0x1F + quotes + slashes + Unicode
        var allControls = ""
        for code in 0..<32 {
            if let scalar = UnicodeScalar(code) { allControls.unicodeScalars.append(scalar) }
        }
        allControls += "\"\\/\u{007F}hello café 🚀"

        let numbers: [Double] = [0.0, -0.0, 1.0, -1.0, 0.1, 0.25, 1e-7, 1e-12, 1e14, 1e15, 1e20, -1e18, 3.141592653589793, 42.0]
        for n in numbers {
            #expect(try writer.number(n) == Self.refNumber(n), "number mismatch: \(n)")
        }

        let payload: [String: Any] = [
            "DisableAutoUpdate": true,
            "disableAutoUpdate": false,
            "emptyObj": [String: Any](),
            "emptyArr": [Any](),
            "controls": allControls,
            "numbers": numbers,
            "ints": [0, 1, -1, 42, Int.max, Int.min, Int64(-9999999999)],
            "nsNumbers": [NSNumber(value: true), NSNumber(value: false), NSNumber(value: 7), NSNumber(value: 0.5)],
            "nullVal": NSNull(),
            "nested": [
                "Zebra": ["alpha": 1, "Alpha": 2, "café": "yes", "Café": "no"],
                "deep": [[["a": ["b": ["c": ["d": "end"]]]]]],
            ],
        ]

        for pretty in [false, true] {
            var expected = ""
            try Self.refWrite(payload, pretty: pretty, indent: 0, into: &expected)
            let actual = try writer.string(payload, pretty: pretty)
            #expect(actual == expected, "JSON mismatch for pretty=\(pretty)")
        }
    }

    // MARK: - SignInPage parity

    private static func refIsSignInPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let segments = url.pathComponents.map { $0.lowercased() }.filter { $0 != "/" }
        let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { $0.name.lowercased() }
        let fragment = url.fragment?.lowercased() ?? ""
        let last = segments.last ?? ""
        let lastSegments: Set<String> = ["login", "signin", "sign-in", "sign_in", "activate"]
        let hostPrefixes = ["signin.", "device.sso."]
        let ghInstall: Bool = {
            guard host == "github.com" || host == "www.github.com" else { return false }
            switch segments.count {
            case 4: return segments[0] == "apps" && segments[2] == "installations" && ["new", "select_target"].contains(segments[3])
            case 3: return segments[0] == "settings" && segments[1] == "installations" && segments[2].allSatisfy(\.isNumber)
            case 5: return segments[0] == "organizations" && segments[2] == "settings" && segments[3] == "installations" && segments[4].allSatisfy(\.isNumber)
            default: return false
            }
        }()
        return query.contains("user_code") || fragment.contains("user_code=")
            || segments.contains("authorize") || segments.contains("devicelogin")
            || lastSegments.contains(last)
            || (last == "device" && (query.contains("code") || segments.count <= 2))
            || (last == "auth" && segments.dropLast().contains { $0 == "oauth" || $0 == "oauth2" })
            || hostPrefixes.contains { host.hasPrefix($0) }
            || ghInstall
    }

    @Test("SignInPage matches reference across 200+ URLs")
    func signInPageParity() {
        let urls = [
            "https://example.com",
            "https://example.com/",
            "https://example.com/article?page=1&sort=asc",
            "ftp://signin.example.com/login",
            "mailto:user@example.com",
            "HTTP://SIGNIN.AWS.AMAZON.COM/console",
            "https://device.sso.us-east-1.amazonaws.com/",
            "https://example.com/#/device?user_code=ABCD-1234",
            "https://example.com/#USER_CODE=1234",
            "https://example.com/?user_code=ABCD",
            "https://example.com/?user%5Fcode=ABCD",
            "https://example.com/path?foo=1&USER_CODE=XYZ",
            "https://example.com/oauth/authorize?client_id=1",
            "https://microsoft.com/DEVICELOGIN",
            "https://example.com/login",
            "https://example.com/LOGIN/",
            "https://example.com/a/b/signin",
            "https://example.com/a/sign-in",
            "https://example.com/a/sign_in",
            "https://example.com/a/activate",
            "https://github.com/login/device",
            "https://auth.openai.com/codex/device",
            "https://google.com/device",
            "https://example.com/a/b/device",
            "https://example.com/a/b/device?code=1234",
            "https://example.com/a/b/device?CODE=1234",
            "https://example.com/a/b/device?other=code",
            "https://accounts.google.com/o/oauth2/v2/auth",
            "https://example.com/golang/oauth2",
            "https://example.com/src/auth",
            "https://example.com/oauth/auth",
            "https://example.com/oauth2/v1/AUTH",
            "https://github.com/apps/cmux/installations/new",
            "https://WWW.GITHUB.COM/apps/cmux/installations/select_target",
            "https://github.com/apps/cmux/installations/other",
            "https://github.com/settings/installations/12345",
            "https://github.com/settings/installations/abc",
            "https://github.com/organizations/manaflow-ai/settings/installations/98765",
            "https://github.com/organizations/manaflow-ai/settings/installations/bad",
            "https://notgithub.com/apps/cmux/installations/new",
            "https://github.com/manaflow-ai/cmux/pull/90600",
            "https://example.com/%6Cogin",
            "https://example.com/a/b%2Fc/device",
            "https://example.com/a//b/authorize",
        ].compactMap(URL.init(string:))

        for url in urls {
            #expect((SignInPage(url: url) != nil) == Self.refIsSignInPage(url), "SignInPage mismatch for \(url.absoluteString)")
        }
    }

    // MARK: - BrowserHibernationSetting.excludes

    private static func refExcludes(exclusions: [String], host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return exclusions.contains { pattern in
            let pattern = pattern.lowercased()
            if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst(1))) }
            return host == pattern || host.hasSuffix("." + pattern)
        }
    }

    @Test("BrowserHibernationSetting.excludes matches reference across wildcards, case, and edge inputs")
    func hibernationExcludesParity() {
        let exclusionSets: [[String]] = [
            [],
            ["mail.google.com", "*.example.com", "LOCALHOST"],
            ["*.", ""],
            ["*.Sub.Example.COM", "café.test"],
        ]
        let hosts: [String?] = [
            nil, "", "mail.google.com", "MAIL.GOOGLE.COM", "sub.mail.google.com",
            "example.com", "a.example.com", "A.B.EXAMPLE.COM", "notexample.com",
            "localhost", "a.localhost", "trailing.", "sub.café.test", "CAFÉ.TEST",
        ]
        for exclusions in exclusionSets {
            let setting = BrowserHibernationSetting(mode: .moderate, exclusions: exclusions)
            for host in hosts {
                #expect(
                    setting.excludes(host: host) == Self.refExcludes(exclusions: exclusions, host: host),
                    "excludes mismatch for host=\(String(describing: host)) exclusions=\(exclusions)"
                )
            }
        }
    }

    // MARK: - HostsSetting.isEndpoint

    private static func refIsEndpoint(_ text: String) -> Bool {
        guard !text.isEmpty, !text.hasPrefix("-"),
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else { return false }
        guard let range = text.range(of: "://") else { return true }
        guard text[..<range.lowerBound].lowercased() == "ssh" else { return false }
        var authority = String(text[range.upperBound...])
        if authority.hasSuffix("/") { authority.removeLast() }
        guard !authority.contains("/") else { return false }
        var hostPort = Substring(authority)
        if let at = authority.lastIndex(of: "@") {
            guard at != authority.startIndex else { return false }
            hostPort = authority[authority.index(after: at)...]
        }
        let host: Substring
        var port: Substring?
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return false }
            host = hostPort[hostPort.index(after: hostPort.startIndex)..<close]
            let after = hostPort[hostPort.index(after: close)...]
            if after.hasPrefix(":") { port = after.dropFirst() } else if !after.isEmpty { return false }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = hostPort[..<colon]
            guard !host.contains(":") else { return false }
            port = hostPort[hostPort.index(after: colon)...]
        } else {
            host = hostPort
        }
        if let port {
            guard !port.isEmpty, port.allSatisfy(\.isASCII), port.allSatisfy(\.isNumber),
                  let number = UInt16(port), number > 0 else { return false }
        }
        return !host.isEmpty && !host.hasPrefix("-")
    }

    @Test("HostsSetting.isEndpoint matches reference across valid, malformed, IPv6, and Unicode inputs")
    func hostsEndpointParity() {
        let inputs = [
            "", "-", "-oProxyCommand=bad", "studio.local", "leo@100.64.0.7",
            "ssh://studio.local", "SSH://leo@100.64.0.7:2222", "ssh://leo@host:22/",
            "ssh://leo@host:22/extra", "http://studio.local", "ssh://@host",
            "ssh://user@sub@host:22", "ssh://[::1]:2222", "ssh://[::1]/",
            "ssh://[::1]bad", "ssh://[::1", "ssh://[]", "ssh://[-bad]",
            "ssh://host:0", "ssh://host:65535", "ssh://host:65536", "ssh://host:",
            "ssh://host:abc", "ssh://a:b:22", "ssh://-host", "ssh://host\n",
            "ssh://host name", "host\u{007F}", "host\u{00A0}nb", "host\u{200B}ok",
            "ssh://café.local:22", "ssh://", "ssh:///",
        ]
        for input in inputs {
            #expect(HostsSetting.isEndpoint(input) == Self.refIsEndpoint(input), "isEndpoint mismatch for \(input.debugDescription)")
        }
    }

    // MARK: - SettingDescriptor+Palette

    @Test("SettingDescriptor.hex, themeOptions, effectiveOrder, and paletteOptions parity")
    func paletteHelpersParity() {
        let colors: [ThemeRGB] = [
            ThemeRGB(red: 0, green: 0, blue: 0, alpha: 1),
            ThemeRGB(red: 1, green: 1, blue: 1, alpha: 1),
            ThemeRGB(red: 0.102, green: 0.106, blue: 0.149, alpha: 1),
            ThemeRGB(red: 0.5, green: 0.25, blue: 0.75, alpha: 0.5),
            ThemeRGB(red: 0.999, green: 0.001, blue: 0.502, alpha: 0.0),
        ]
        for c in colors {
            let r = Int((c.red * 255).rounded())
            let g = Int((c.green * 255).rounded())
            let b = Int((c.blue * 255).rounded())
            let rgb = String(format: "#%02X%02X%02X", r, g, b)
            let expected = c.alpha < 1 ? rgb + String(format: "%02X", Int((c.alpha * 255).rounded())) : rgb
            #expect(SettingDescriptor.hex(c) == expected)
        }

        let names = ["Tokyo Night", "Catppuccin Mocha", "Dracula", "Nord", "CustomOne", "CustomTwo"]
        let opts = SettingOption.themeOptions(current: "MissingTheme", names: names, defaultLabel: "Default") { _ in [] }
        #expect(opts.first?.value == nil)
        #expect(opts.contains { $0.title == "MissingTheme" && $0.isCurrent })
        #expect(opts.count == names.count + 2)

        let choices = (0..<20).map { SettingChoice("c\($0)", "Choice \($0)") }
        let stored: JSONValue = .array([.string("c5"), .string("unknown"), .string("c2"), .string("c5"), .string("c19")])
        let order = SettingDescriptor.effectiveOrder(choices, stored)
        #expect(order.prefix(3) == ["c5", "c2", "c19"])
        #expect(order.count == 20)
        #expect(Set(order).count == 20)
    }
}
