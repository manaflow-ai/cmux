import Foundation
import Testing
@testable import CmuxNextOnboarding

@Suite("Wave 36A Onboarding pure Swift runtime parity")
struct Wave36AOnboardingRuntimeParityTests {
    private static func refPrivacyFolder(path: String, home: URL) -> PrivacyFolder? {
        let lowered = path.lowercased()
        return PrivacyFolder.allCases.first { kind in
            kind.roots(home: home).contains { root in
                let r = root.lowercased()
                return lowered == r || lowered.hasPrefix(r + "/")
            }
        }
    }

    private static func refIsSharePagePath(_ path: String) -> Bool {
        var parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if parts.last == "", parts.count == 4 { parts.removeLast() }
        guard parts.count == 3, parts[0].isEmpty, parts[1] == "g" || parts[1] == "i" else { return false }
        let id = parts[2]
        return (16...128).contains(id.count)
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
    }

    private static func refTrustKey(_ host: String) -> String {
        var key = host.trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("["), key.hasSuffix("]") { key = String(key.dropFirst().dropLast()) }
        let zone = key.firstIndex(of: "%").map { String(key[$0...]) } ?? ""
        let address = String(key.dropLast(zone.count))
        return String(decoding: address.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self) + zone
    }

    private static func refCwdField(in line: Data.SubSequence) -> String? {
        let text = String(decoding: line, as: UTF8.self)
        guard let key = text.range(of: #""cwd":""#) ?? text.range(of: #""cwd": ""#) else { return nil }
        var literal = "\""
        var escaped = false
        for character in text[key.upperBound...] {
            literal.append(character)
            if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { break }
        }
        guard literal.count > 2, literal.hasSuffix("\""),
              let value = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed) as? String,
              !value.isEmpty else { return nil }
        return value
    }

    @Test("PrivacyFolder.of and containing parity across ASCII, mixed-case, and Unicode homes")
    func privacyFolderParity() {
        let homes = [
            "/Users/alice",
            "/Users/Alice/",
            "/",
            "/Users/café",
            "/Users/alice/../leo",
        ]
        let candidates = [
            "/Users/alice", "/Users/alice/Projects/cmux", "/Users/alice/Desktop", "/Users/alice/desktop/shot.png",
            "/Users/alice/Desktop2/file", "/Users/alice/Documents/notes", "/Users/alice/DOWNLOADS/a.zip",
            "/Users/alice/Library/Mobile Documents/iCloud~md", "/Users/alice/Library/CloudStorage/Dropbox",
            "/Users/alice/Library/Mail/V10", "/Users/alice/Library/Containers/foo",
            "/Volumes", "/Volumes/SSD/repo", "/VolumesExtra/repo", "/Network/share", "/net/host",
            "/Desktop", "/Users/café/Desktop/a", "/Users/CAFÉ/Documents/b",
        ]
        for homeStr in homes {
            let homeURL = URL(fileURLWithPath: homeStr, isDirectory: true)
            for path in candidates {
                let expected = Self.refPrivacyFolder(path: path, home: homeURL)
                #expect(PrivacyFolder.of(path: path, home: homeURL) == expected, "of mismatch home=\(homeStr) path=\(path)")
                #expect(PrivacyFolder.containing(path, homePath: homeStr) == expected, "containing mismatch home=\(homeStr) path=\(path)")
            }
        }
    }

    @Test("ExternalOpenRouter validators, SSHLinkTarget.trustKey, and ShellQuote.quote parity")
    func externalOpenRouteParity() {
        let sharePaths = [
            "", "/", "/g/", "/g/short123", "/g/0123456789abcdef", "/g/0123456789abcdef/",
            "/i/ABCDEFGHIJKLMNOP_123-xyz", "/i/ABCDEFGHIJKLMNOP_123-xyz/",
            "/g/0123456789abcdef//", "/x/0123456789abcdef", "/g/0123456789abcde!",
            "/g/" + String(repeating: "a", count: 128), "/g/" + String(repeating: "a", count: 129),
            "/g/0123456789abcdeé", "g/0123456789abcdef",
        ]
        for p in sharePaths {
            #expect(ExternalOpenRouter.isSharePagePath(p) == Self.refIsSharePagePath(p), "isSharePagePath mismatch for \(p)")
        }

        let tokens = [
            "", "-", "-oProxyCommand=x", "example.com", "fe80::1%en0", "user_name-1.2",
            "bad host", "bad/host", "café", "a+b:c", String(repeating: "a", count: 65),
            String(repeating: "a", count: 129), String(repeating: "a", count: 254),
        ]
        for t in tokens {
            let expHost = !t.isEmpty && !t.hasPrefix("-") && t.count <= 253
                && t.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-_:%".unicodeScalars.contains($0)) }
            let expLogin = !t.isEmpty && !t.hasPrefix("-") && t.count <= 64
                && t.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
            let expMan = !t.hasPrefix("-") && t.count <= 128
                && t.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._+:-".unicodeScalars.contains($0) }
            #expect(ExternalOpenRouter.isHostName(t) == expHost, "isHostName mismatch for \(t)")
            #expect(ExternalOpenRouter.isLogin(t) == expLogin, "isLogin mismatch for \(t)")
            #expect(ExternalOpenRouter.isManToken(t) == expMan, "isManToken mismatch for \(t)")
        }

        let hosts = [
            "", "   ", "Example.COM", "  [FE80::1%EN0]  ", "[::1]", "[", "[]",
            "host.local", "\u{212A}elvin.com", "\u{00A0}HOST.COM\u{00A0}", "a%B%C",
        ]
        for h in hosts {
            #expect(SSHLinkTarget.trustKey(h) == Self.refTrustKey(h), "trustKey mismatch for \(h.debugDescription)")
        }

        let quotes = ["", "simple", "/Users/alice/Projects/cmux", "it's", "'''", "a'b'c", "café's"]
        for q in quotes {
            let expected = "'" + q.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
            #expect(ShellQuote.quote(q) == expected, "ShellQuote mismatch for \(q)")
        }
    }

    @Test("AgentProjectScan recordedCwd and cwdField parity")
    func agentProjectScanCwdParity() {
        let lines: [String] = [
            #"{"type":"session_meta","payload":{"cwd":"/Users/alice/Projects/cmux","big":"# + String(repeating: "x", count: 5000),
            #"{"cwd": "/Users/alice/My \"Quoted\" Dir/sub","truncated":true"#,
            #"{"cwd": "/Users/alice/caf\u00e9/app", "broken":"#,
            #"{"cwd":"","other":1"#,
            #"{"no_cwd_here":true"#,
            #"{"cwd":"/Users/alice/unterminated"#,
        ]
        for line in lines {
            let data = Data(line.utf8)
            #expect(AgentProjectScan.cwdField(in: data[...]) == Self.refCwdField(in: data[...]), "cwdField mismatch for \(line.prefix(40))")
        }

        let claudeJSONL = Data((
            #"{"type":"progress","data":{"step":1}}"# + "\n" +
            #"{"type":"user","cwd":"/Users/alice/Projects/alpha","message":"hi"}"# + "\n"
        ).utf8)
        #expect(AgentProjectScan.recordedCwd(.claudeCode, data: claudeJSONL) == "/Users/alice/Projects/alpha")

        let codexJSONL = Data((
            #"{"type":"event_msg","payload":{"cwd":"/wrong"}}"# + "\n" +
            #"{"type":"session_meta","payload":{"cwd":"/Users/alice/Projects/codex-app"}}"# + "\n"
        ).utf8)
        #expect(AgentProjectScan.recordedCwd(.codex, data: codexJSONL) == "/Users/alice/Projects/codex-app")

        let escapedKeyJSONL = Data(#"{"\u0063wd":"/Users/alice/Projects/escaped"}"#.utf8)
        #expect(AgentProjectScan.recordedCwd(.claudeCode, data: escapedKeyJSONL) == "/Users/alice/Projects/escaped")
    }
}
