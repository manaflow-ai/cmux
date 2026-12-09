import CMUXAuthCore
@testable import CmuxNextCloud
import Foundation
import Testing

/// The Cloud control plane's account routes: where a request goes and what it carries.
@Suite struct CloudAccountAPITests {
    actor Sent {
        var requests: [URLRequest] = []
        func note(_ request: URLRequest) { requests.append(request) }
    }

    struct SignedOut: Error {}

    static let origin = URL(string: "https://api.example.test")!

    func api(space: CMUXBuildSpaceState = .nightly, team: String? = "team_1", sent: Sent = Sent(), status: Int = 200,
             body: String = "{}") -> CloudAccountAPI {
        CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: Self.origin, environment: [:]), buildSpace: space,
                        bearer: { "access-1" }, team: { team }, transport: { request in
            await sent.note(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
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

    @Test func aReadCarriesTheBearerTheAccountTokenAndTheTeam() throws {
        let request = try api().request("GET", "v1/model-route/inference", bearer: "access-1", team: "team_1")
        #expect(request.url?.absoluteString == "https://api.example.test/v1/cloud/v2/v1/model-route/inference")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
        #expect(request.value(forHTTPHeaderField: CloudAccountAPI.accountTokenHeader) == "access-1")
        #expect(request.value(forHTTPHeaderField: CloudAccountAPI.teamHeader) == "team_1")
        #expect(request.value(forHTTPHeaderField: CMUXBuildSpace.headerName) == nil)
        #expect(request.value(forHTTPHeaderField: "X-Stack-Refresh-Token") == nil)
        #expect(request.httpBody == nil)
    }

    @Test func noTeamSendsNoTeamHeaderAndAWriteCarriesItsJSON() throws {
        let request = try api().request("PUT", "v1/model-route/retention", body: Data(#"{"consent":true}"#.utf8), bearer: "a", team: " ")
        #expect(request.value(forHTTPHeaderField: CloudAccountAPI.teamHeader) == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.httpBody == Data(#"{"consent":true}"#.utf8))
    }

    @Test func aTaggedDevBuildNamesItsSpaceAndAnUntaggedOneSendsNothing() async throws {
        let dev = CMUXBuildSpaceState(devBuild: true, devTag: "cloud-v2-inf16")
        let request = try api(space: dev).request("GET", "v1/account/usage", bearer: "a", team: nil)
        #expect(request.value(forHTTPHeaderField: CMUXBuildSpace.headerName) == "dev:cloud-v2-inf16")

        let sent = Sent()
        let untagged = api(space: CMUXBuildSpaceState(devBuild: true, devTag: nil), sent: sent)
        await #expect(throws: CMUXBuildSpaceError.self) { _ = try await untagged.send("GET", "v1/account/usage") }
        #expect(await sent.requests.isEmpty)
    }

    @Test func aRefusalIsAnAnswerAndSignedOutSendsNothing() async throws {
        let sent = Sent()
        let reply = try await api(sent: sent, status: 403, body: #"{"error":"purchases are not available here"}"#).send("POST", "v1/model-route/credits/checkout", body: Data("{}".utf8))
        #expect(reply.status == 403)
        #expect(String(decoding: reply.body, as: UTF8.self).contains("purchases are not available here"))
        #expect(await sent.requests.count == 1)

        let none = Sent()
        let signedOut = CloudAccountAPI(baseURL: Self.origin, buildSpace: .nightly, bearer: { throw SignedOut() }, team: { nil }, transport: { request in
            await none.note(request)
            return (Data(), URLResponse())
        })
        await #expect(throws: SignedOut.self) { _ = try await signedOut.send("GET", "v1/account/usage") }
        #expect(await none.requests.isEmpty)

        let blocked = CloudAccountAPI(baseURL: Self.origin, buildSpace: .nightly, bearer: { "access-1" },
                                      team: { throw CloudAccessToken.Failure.managed }, transport: { request in
            await none.note(request)
            return (Data(), URLResponse())
        })
        await #expect(throws: CloudAccessToken.Failure.managed) { _ = try await blocked.send("GET", "v1/model-route/inference") }
        #expect(await none.requests.isEmpty)
    }
}
