import CMUXAuthCore
@testable import CmuxNextCloud
import Foundation
import Testing

/// The Cloud control plane's account routes: each call is the daemon's `cloud.owner.account` (one `cmux cloud api`
/// request on the child's stdin, never Swift HTTP); a fake child stands in for the bundled cmux. The request itself
/// (path under the mount, headers, body, deadline) is cmux-cloud-api's, tested in `tests/account.rs`.
@Suite struct CloudAccountAPITests {
    nonisolated final class Seen: @unchecked Sendable {
        // @unchecked: `requests` is read and written only under `lock`.
        private let lock = NSLock()
        private var requests: [[String: Any]] = []
        func add(_ request: [String: Any]) { lock.withLock { requests.append(request) } }
        var all: [[String: Any]] { lock.withLock { requests } }
    }

    struct SignedOut: Error {}

    static let origin = URL(string: "https://api.example.test")!

    /// The API with a fake child that records each request and prints `line`.
    func api(space: CMUXBuildSpaceState = .nightly, team: String? = "team_1", seen: Seen = Seen(),
             bearer: @escaping CloudAccountAPI.Bearer = { "access-1" },
             line: String = #"{"ok":true,"body":{"status":200,"body":"{}"}}"#) -> CloudAccountAPI {
        CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: Self.origin, environment: [:]), buildSpace: space,
                        bearer: bearer, team: { team }, run: { input, _ in
            seen.add((try JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:])
            return Data((line + "\n").utf8)
        })
    }

    @Test func cloudIsMountedOnTheAPIOrigin() {
        #expect(CloudAccountAPI.baseURL(apiOrigin: Self.origin, environment: [:]).absoluteString == "https://api.example.test/v1/cloud/v2")
    }

    @Test func aPersonsOwnControlPlaneReplacesItOnlyWhenHTTPSOrLocal() {
        func base(_ value: String) -> String {
            CloudAccountAPI.baseURL(apiOrigin: Self.origin, environment: [CloudAccountAPI.overrideVariable: value]).absoluteString
        }
        #expect(base("http://127.0.0.1:4780/") == "http://127.0.0.1:4780")
        #expect(base("http://localhost:4780") == "http://localhost:4780")
        #expect(base("https://cloud.example.test/v1/cloud/v2") == "https://cloud.example.test/v1/cloud/v2")
        // The token never goes in the clear to another computer, nor to an address with a login or query of its own.
        #expect(base("http://cloud.example.test") == "https://api.example.test/v1/cloud/v2")
        #expect(base("https://user@cloud.example.test") == "https://api.example.test/v1/cloud/v2")
        #expect(base("https://cloud.example.test?x=1") == "https://api.example.test/v1/cloud/v2")
        #expect(base("  ") == "https://api.example.test/v1/cloud/v2")
    }

    @Test func aReadIsTheDaemonsAccountCallAsThePersonInTheTeam() async throws {
        let seen = Seen()
        let reply = try await api(seen: seen, line: #"{"ok":true,"body":{"status":200,"body":"{\"state\":\"off\"}"}}"#)
            .send("GET", "v1/model-route/inference")
        #expect(reply.status == 200)
        #expect(String(decoding: reply.body, as: UTF8.self) == #"{"state":"off"}"#)
        let request = try #require(seen.all.first)
        #expect(request["call"] as? String == "owner.account")
        #expect(request["auth"] as? String == "owner")
        #expect(request["api"] as? String == "https://api.example.test/v1/cloud/v2")
        #expect(request["credential"] as? String == "access-1")
        #expect(request["team"] as? String == "team_1")
        #expect(request["refresh"] == nil)
        let args = try #require(request["args"] as? [String: Any])
        #expect(args["method"] as? String == "GET")
        #expect(args["path"] as? String == "v1/model-route/inference")
        #expect(args["timeout_ms"] as? Int == 15_000)
        #expect(args["body_json"] == nil)
    }

    @Test func aWriteCarriesItsJSONTextAndABlankTeamNamesNone() async throws {
        let seen = Seen()
        _ = try await api(team: " ", seen: seen).send("PUT", "v1/model-route/retention", body: Data(#"{"consent":true}"#.utf8))
        let request = try #require(seen.all.first)
        #expect(request["team"] == nil)
        let args = try #require(request["args"] as? [String: Any])
        #expect(args["method"] as? String == "PUT")
        #expect(args["body_json"] as? String == #"{"consent":true}"#)
    }

    @Test func anUntaggedDevBuildRunsNothing() async throws {
        let seen = Seen()
        let tagged = api(space: CMUXBuildSpaceState(devBuild: true, devTag: "cloud-v2-inf16"), seen: seen)
        _ = try await tagged.send("GET", "v1/account/usage")
        #expect(seen.all.count == 1)

        let none = Seen()
        let untagged = api(space: CMUXBuildSpaceState(devBuild: true, devTag: nil), seen: none)
        await #expect(throws: CMUXBuildSpaceError.self) { _ = try await untagged.send("GET", "v1/account/usage") }
        #expect(none.all.isEmpty)
    }

    @Test func aRefusalIsAnAnswerAndSignedOutRunsNothing() async throws {
        let seen = Seen()
        let refused = #"{"ok":true,"body":{"status":403,"body":"{\"error\":\"purchases are not available here\"}"}}"#
        let reply = try await api(seen: seen, line: refused).send("POST", "v1/model-route/credits/checkout", body: Data("{}".utf8))
        #expect(reply.status == 403)
        #expect(String(decoding: reply.body, as: UTF8.self).contains("purchases are not available here"))
        #expect(seen.all.count == 1)

        let none = Seen()
        let signedOut = api(seen: none, bearer: { throw SignedOut() })
        await #expect(throws: CloudAPIError.notSignedIn) { _ = try await signedOut.send("GET", "v1/account/usage") }
        #expect(none.all.isEmpty)

        // A team that cannot be used (a managed-team restriction) throws before the daemon is asked.
        let blocked = CloudAccountAPI(baseURL: Self.origin, buildSpace: .nightly, bearer: { "access-1" },
                                      team: { throw CloudAccessToken.Failure.managed }, run: { input, _ in
            none.add((try JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:])
            return Data()
        })
        await #expect(throws: CloudAccessToken.Failure.managed) { _ = try await blocked.send("GET", "v1/model-route/inference") }
        #expect(none.all.isEmpty)
    }

    @Test func noAnswerThrowsTheDaemonsFailureAndNoCmuxRunsNothing() async {
        let late = api(line: #"{"ok":false,"error":{"kind":"timed_out","path":"/v1/account/usage"}}"#)
        await #expect(throws: CloudAPIError.timedOut("/v1/account/usage")) { _ = try await late.send("GET", "v1/account/usage") }
        let notARoute = api(line: #"{"ok":false,"error":{"kind":"transport","message":"not a Cloud account route"}}"#)
        await #expect(throws: CloudAPIError.transport("not a Cloud account route")) { _ = try await notARoute.send("GET", "v1/ops") }
        let noCmux = CloudAccountAPI(baseURL: Self.origin, buildSpace: .nightly, bearer: { "access-1" }, team: { nil })
        await #expect(throws: CloudAPIError.transport("cmux is not available")) { _ = try await noCmux.send("GET", "v1/account/usage") }
    }
}
