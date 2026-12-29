import Foundation
import Testing
@testable import CmuxNextCloud

@Suite("Wave39CCloudRuntimeParity")
nonisolated struct Wave39CCloudRuntimeParityTests {
    private enum Baseline {
        static let installRegex = try? NSRegularExpression(pattern: #"^(/apps/[A-Za-z0-9-]+/installations/new(/permissions)?|/login/oauth/authorize)$"#)
        static let configureRegex = try? NSRegularExpression(pattern: #"^(/organizations/[A-Za-z0-9-]+)?/settings/installations/[0-9]+$"#)
        static let slugRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9-]{1,100}$"#)
        static let teamRegex = try? NSRegularExpression(pattern: #"^team_[0-9a-f]{20}$"#)
        static let ownerRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9_.-]{1,100}$"#)
        static let chiefRegex = try? NSRegularExpression(pattern: #"^agent_[0-9A-HJKMNP-TV-Z]{26}$"#)

        static func match(_ regex: NSRegularExpression?, _ s: String) -> Bool {
            regex?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }

        static func idempotencyKey(state: String, code: String?, installationID: String?, setupAction: String?) -> String {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in "\(code ?? "")\n\(installationID ?? "")\n\(setupAction ?? "")".utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
            let hex = String(hash, radix: 16)
            return "complete:" + String(state.suffix(40)) + ":" + String(repeating: "0", count: 16 - hex.count) + hex
        }

        static func claims(_ state: String) -> [String: Any]? {
            let parts = state.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
            guard let data = Data(base64Encoded: payload) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        static func isCoalescableRead(_ path: String) -> Bool {
            let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed == "v1/read" || trimmed.hasSuffix("/v1/read")
        }
    }

    @Test func validatorsDifferentialParity() {
        let paths = [
            "/login/oauth/authorize",
            "/login/oauth/authorize/",
            "/apps/cmux-app/installations/new",
            "/apps/cmux-app/installations/new/permissions",
            "/apps/cmux-app/installations/new/extra",
            "/apps//installations/new",
            "/apps/bad_slug/installations/new",
            "/settings/installations/12345",
            "/settings/installations/",
            "/settings/installations/12a3",
            "/organizations/manaflow-ai/settings/installations/999",
            "/organizations//settings/installations/999",
            "/organizations/bad_org/settings/installations/999",
            "", "/", "/apps/a/installations/new",
        ]
        for p in paths {
            #expect(CloudGitHubFastPath.isValidInstallationPath(p) == Baseline.match(Baseline.installRegex, p))
            #expect(CloudGitHubFastPath.isValidConfigurePath(p) == Baseline.match(Baseline.configureRegex, p))
        }

        let slugs = ["", "a", "cmux-app-1", String(repeating: "a", count: 100), String(repeating: "a", count: 101), "bad_slug", "bad.slug", "bad/slug", "café"]
        for s in slugs {
            #expect(CloudGitHubFastPath.isValidAppSlug(s) == Baseline.match(Baseline.slugRegex, s))
            #expect(CloudGitHubFastPath.isValidRepoOwner(s) == Baseline.match(Baseline.ownerRegex, s))
        }

        let teams = [
            "team_0123456789abcdef0123",
            "team_0123456789ABCDEF0123",
            "team_0123456789abcdef012",
            "team_0123456789abcdef01234",
            "team_0123456789abcdef012g",
            "user_0123456789abcdef0123",
            "",
        ]
        for t in teams {
            #expect(CloudGitHubFastPath.isValidTeamID(t) == Baseline.match(Baseline.teamRegex, t))
        }

        let chiefs = [
            "agent_0123456789ABCDEFGHJKMNPQRS",
            "agent_0123456789ABCDEFGHJKMNPQRT",
            "agent_0123456789ABCDEFGHJKMNPQRI",
            "agent_0123456789ABCDEFGHJKMNPQRL",
            "agent_0123456789ABCDEFGHJKMNPQRO",
            "agent_0123456789ABCDEFGHJKMNPQRU",
            "agent_0123456789abcdefghjkmnpqrs",
            "agent_SHORT",
            "chief_0123456789ABCDEFGHJKMNPQRS",
            "agent_" + String(repeating: "Z", count: 26),
            "agent_" + String(repeating: "0", count: 26),
            "agent_" + String(repeating: "0", count: 25),
            "agent_" + String(repeating: "0", count: 27),
        ]
        for c in chiefs {
            #expect(CloudDaemon.isChiefID(c) == Baseline.match(Baseline.chiefRegex, c))
        }
    }

    @Test func jwtBase64URLAndIdempotencyParity() throws {
        let payloads: [[String: Any]] = [
            ["team": "team_0123456789abcdef0123", "repo": "manaflow-ai/cmux", "exp": 1791600000, "provider": "github"],
            ["team": "team_aaaaaaaaaaaaaaaaaaaa", "repo": "org.name/repo", "exp": 1800000000.5],
            ["exp": 0],
            ["nested": ["a": "b", "x": "y?z=1&w=2"]],
        ]
        for dict in payloads {
            let json = try JSONSerialization.data(withJSONObject: dict)
            let b64 = json.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            let jwt = "eyJhbGciOiJIUzI1NiJ9.\(b64).sig_part_123"
            let got = CloudGitHubCompletion.claims(jwt)
            let exp = Baseline.claims(jwt)
            #expect((got?["team"] as? String) == (exp?["team"] as? String))
            #expect((got?["repo"] as? String) == (exp?["repo"] as? String))
            #expect((got?["exp"] as? Double) == (exp?["exp"] as? Double))

            let url = try #require(URL(string: "https://github.com/apps/cmux/installations/new?foo=bar&state=\(jwt)&baz=1"))
            let expiry = CloudGitHubApp.authorizationExpiry(url)
            if let e = dict["exp"] as? Double {
                #expect(expiry == Date(timeIntervalSince1970: e))
            } else if let e = dict["exp"] as? Int {
                #expect(expiry == Date(timeIntervalSince1970: Double(e)))
            }
        }

        for bad in ["", "a.b", "a.b.c.d", "a.!!!.c", "a..c"] {
            #expect((CloudGitHubCompletion.claims(bad) == nil) == (Baseline.claims(bad) == nil))
        }

        let states = ["a.b.c", String(repeating: "x", count: 60), "short.state.token"]
        let codes: [String?] = [nil, "", "abc123", "code-with-utf8-é"]
        let installs: [String?] = [nil, "", "12345678"]
        let actions: [String?] = [nil, "install", "update", "request"]
        var checked = 0
        for st in states {
            for co in codes {
                for ins in installs {
                    for act in actions {
                        let got = CloudGitHubFastPath.idempotencyKey(state: st, code: co, installationID: ins, setupAction: act)
                        let exp = Baseline.idempotencyKey(state: st, code: co, installationID: ins, setupAction: act)
                        #expect(got == exp)
                        checked += 1
                    }
                }
            }
        }
        #expect(checked == 144)
    }

    @Test func installHTTPTransportCoalescableReadParity() {
        let paths = [
            "", "/", "///", "v1/read", "/v1/read", "/v1/read/", "///v1/read///",
            "api/v1/read", "/api/v1/read/", "v1/write", "v1/read/extra", "xv1/read",
        ]
        for p in paths {
            #expect(InstallHTTPTransport.isCoalescableRead(p) == Baseline.isCoalescableRead(p))
        }
    }
}
