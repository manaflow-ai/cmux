import CmuxNextPageContract
import Foundation
import Testing
@testable import CmuxNextAgentIntegrations

@Suite("Wave50BAgentIntegrationsRuntimeParityTests")
struct Wave50BAgentIntegrationsRuntimeParityTests {
    private static let refRepoRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$"#)
    private static let refPOSIX = Locale(identifier: "en_US_POSIX")

    private static func refRepoValid(_ repository: String) -> Bool {
        refRepoRegex?.firstMatch(in: repository, range: NSRange(repository.startIndex..., in: repository)) != nil
    }

    private static func refSpendCap(_ cap: Double) -> String? {
        guard cap > 0, cap.isFinite else { return nil }
        let formatted = String(format: "%.2f", locale: refPOSIX, cap)
        return Double(formatted) == cap ? formatted : nil
    }

    private static func refLastLine(_ data: Data) -> JSONValue? {
        if let whole = try? JSONValue.parse(data) { return whole }
        let last = String(data: data, encoding: .utf8)?.split(separator: "\n").last.map { Data($0.utf8) } ?? Data()
        return try? JSONValue.parse(last)
    }

    @Test func developerTokensRepositoryAndSpendCapMatchReference() throws {
        let repos = [
            "", "/", "owner/", "/repo", "-owner/repo", "owner/repo", "a/b",
            "0/._-", "manaflow-ai/cmux.next_1-2", "owner/repo/extra",
            String(repeating: "a", count: 39) + "/" + String(repeating: "b", count: 100),
            String(repeating: "a", count: 40) + "/b",
            "a/" + String(repeating: "b", count: 101),
            "own_er/repo", "café/repo", "owner/café",
        ]
        for repo in repos {
            #expect(SettingsDeveloperTokens.isValidRepository(repo) == Self.refRepoValid(repo), "repo mismatch: \(repo)")
        }
        #expect(!SettingsDeveloperTokens.isValidRepository("owner/repo\n"))

        let caps: [Double] = [
            -1.0, 0.0, Double.nan, Double.infinity, 0.001, 0.01, 0.1, 0.25, 0.99,
            1.0, 1.005, 10.5, 25.50, 99.99, 123456.78, 123456.789, 1e14,
        ]
        for cap in caps {
            #expect(SettingsDeveloperTokens.formatSpendCap(cap) == Self.refSpendCap(cap), "cap mismatch: \(cap)")
        }

        #expect(try SettingsDeveloperTokens.scopes(["scopes": ["usage", "machines", "usage"]]) == ["machines", "usage"])
        #expect(try SettingsDeveloperTokens.scopes(["scopes": ["chats"]]) == ["chats"])
        #expect(throws: PageError.self) { _ = try SettingsDeveloperTokens.scopes(["scopes": []]) }
        #expect(throws: PageError.self) { _ = try SettingsDeveloperTokens.scopes(["scopes": ["admin"]]) }

        let textSamples = ["", "  ", " ok ", "a\nb", "a\rb", " café ", String(repeating: "x", count: 64), String(repeating: "x", count: 65)]
        for s in textSamples {
            let expected: String? = {
                let v = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return (!v.isEmpty && v.count <= 64 && !v.contains(where: \.isNewline)) ? v : nil
            }()
            #expect(SettingsDeveloperTokens.text(["k": .string(s)], "k", limit: 64) == expected)
        }
    }

    @Test func lastLineAndServerNameValidationMatchReference() async {
        let payloads: [Data] = [
            Data(),
            Data("\n\n\n".utf8),
            Data(#"{"ok":true,"count":3}"#.utf8),
            Data("{\n  \"ok\": true,\n  \"pretty\": [1, 2]\n}\n".utf8),
            Data("progress 1\nprogress 2\n{\"ok\":true,\"servers\":[{\"name\":\"s1\"}]}\n\n".utf8),
            Data("not json at all\nstill not json".utf8),
            Data("progress 日本語\n{\"why\":\"denied 🚀\"}\n".utf8),
        ]
        for data in payloads {
            let expected = Self.refLastLine(data)
            #expect(SettingsAgentMcpServers.lastLine(data) == expected)
            #expect(SettingsIntegrationsHub.lastLine(data) == expected)
            #expect(await SettingsAgentSkills.lastJSON(data) == expected)
        }

        let names = ["", "linear", "my_server-01", "bad name", "bad.name", "café",
                     String(repeating: "a", count: 64), String(repeating: "a", count: 65)]
        for name in names {
            let expected = !name.isEmpty && name.count <= 64
                && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" }
            #expect(SettingsAgentMcpServers.isValidServerName(name) == expected)
        }

        let params: JSONValue = ["agent": "claude", "scope": "project", "name": "linear"]
        #expect(SettingsAgentMcpServers.key(params) == "claude:project:linear")

        let refusalOutput = Data("starting...\n{\"why\":\"token expired\"}\n".utf8)
        #expect(await SettingsMcpServers.refusal((1, refusalOutput, Data())) == "token expired")
        #expect(await SettingsMcpServers.refusal((0, refusalOutput, Data())) == nil)
    }
}
