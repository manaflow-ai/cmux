import Foundation
import Testing
@testable import CmuxMobileSandbox

/// The on-device agent's model client against a stubbed router: the teams and models it tries, and the
/// words a refusal becomes.
@Suite(.serialized) struct LinuxAgentModelTests {
    private static let base = URL(string: "https://cloud.example")!

    private func model(teams: [String?] = [nil], models: [String] = ["m1", "m2"]) -> LinuxAgentModel {
        RouterStub.seen = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterStub.self]
        return LinuxAgentModel(baseURL: Self.base, accessToken: { force in force ? "fresh" : "stale" }, teams: teams,
                               models: models, session: URLSession(configuration: configuration))
    }

    @Test func aRefusedTeamMovesToTheNextTeam() async throws {
        RouterStub.answer = { request, body in
            if request.value(forHTTPHeaderField: "x-cmux-team") == nil {
                return (403, #"{"error":{"code":"auth.forbidden","message":"this team cannot use the model router on this deployment yet"}}"#)
            }
            return (200, #"{"content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn"}"#)
        }
        let (_, used) = try await model(teams: [nil, "team_aaaaaaaaaaaaaaaaaaaa"]).send(["max_tokens": .number(10)], preferred: .init())
        #expect(used.team == .some("team_aaaaaaaaaaaaaaaaaaaa"))
        #expect(used.model == "m1")
        #expect(RouterStub.seen.map(\.team) == [nil, "team_aaaaaaaaaaaaaaaaaaaa"])
    }

    @Test func aModelTheRouterDoesNotServeMovesToTheNextModel() async throws {
        RouterStub.answer = { _, body in
            if body.contains("\"model\":\"m1\"") { return (400, #"{"error":{"code":"model.unknown","message":"model not allowed"}}"#) }
            return (200, #"{"content":[]}"#)
        }
        let (_, used) = try await model().send([:], preferred: .init())
        #expect(used.model == "m2")
    }

    @Test func aStaleTokenIsRefreshedOnce() async throws {
        RouterStub.answer = { request, _ in
            request.value(forHTTPHeaderField: "authorization") == "Bearer fresh" ? (200, "{}") : (401, "{}")
        }
        _ = try await model().send([:], preferred: .init())
        #expect(RouterStub.seen.map(\.token) == ["Bearer stale", "Bearer fresh"])
    }

    @Test func noPlanSaysCreditsOrAPaidPlan() async {
        RouterStub.answer = { _, _ in (402, #"{"error":{"code":"inference.plan_required","message":"AI models need cmux credits"}}"#) }
        await #expect(throws: LinuxAgentModel.Failure("The agent's models need cmux credits or a paid plan on this account.")) {
            _ = try await model().send([:], preferred: .init())
        }
    }

    @Test func noCloudAddressSaysSo() async {
        let bare = LinuxAgentModel(baseURL: nil, accessToken: { _ in "t" })
        await #expect(throws: LinuxAgentModel.Failure.self) { _ = try await bare.send([:], preferred: .init()) }
    }

    @Test func onlyRealTeamIDsAreSent() {
        #expect(LinuxAgentModel.isTeamID("team_0123456789abcdef0123"))
        #expect(LinuxAgentModel.isTeamID("6A6635A7-EF50-4D0C-B5AF-D2292155264C"))
        #expect(!LinuxAgentModel.isTeamID("personal"))
        #expect(!LinuxAgentModel.isTeamID("team_short"))
        let model = LinuxAgentModel(baseURL: nil, accessToken: { _ in "" }, teams: [nil, "personal", "team_0123456789abcdef0123"])
        #expect(model.teams == [nil, "team_0123456789abcdef0123"])
    }

    @Test func theFirstRefusalIsTheOneSaid() async {
        RouterStub.answer = { request, _ in
            request.value(forHTTPHeaderField: "x-cmux-team") == nil
                ? (403, #"{"error":{"code":"auth.forbidden","message":"this team cannot use the model router on this deployment yet"}}"#)
                : (403, #"{"error":{"code":"team.not_member","message":"not a member of this team"}}"#)
        }
        await #expect(throws: LinuxAgentModel.Failure("This account can't use cmux's models here yet (this team cannot use the model router on this deployment yet).")) {
            _ = try await model(teams: [nil, "team_0123456789abcdef0123"]).send([:], preferred: .init())
        }
    }

    @Test func theLastWorkingTeamAndModelGoFirst() {
        #expect(LinuxAgentModel.ordered(["a", "b", "c"], first: "c") == ["c", "a", "b"])
        #expect(LinuxAgentModel.ordered(["a", "b"], first: nil) == ["a", "b"])
        #expect(LinuxAgentModel.ordered(["a", "b"], first: "z") == ["a", "b"])
    }

    @Test func theRequestJSONRoundTrips() throws {
        let value = JSONValueLite.from(["a": [1, "two", true, NSNull()]] as [String: Any])
        let data = try value.encoded()
        #expect(String(decoding: data, as: UTF8.self) == #"{"a":[1,"two",true,null]}"#)
    }
}

/// A router answering from `answer`, recording each request's team and bearer.
final class RouterStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (URLRequest, String) -> (Int, String) = { _, _ in (500, "") }
    nonisolated(unsafe) static var seen: [(team: String?, token: String?)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append((request.value(forHTTPHeaderField: "x-cmux-team"), request.value(forHTTPHeaderField: "authorization")))
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let (status, reply) = Self.answer(request, String(decoding: body, as: UTF8.self))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
