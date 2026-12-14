import Foundation
import Testing
@testable import CmuxTelemetryUplink

/// Answers every request from a script and records them. One suite at a time: the script is global.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var answers: [(status: Int, body: String)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            request.httpBody = data
        }
        Self.requests.append(request)
        let answer = Self.answers.isEmpty ? (status: 202, body: #"{"accepted":1,"rejected":[]}"#) : Self.answers.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct TelemetryUploaderTests {
    private func uploader(token: @escaping @Sendable (Bool) async throws -> String = { force in force ? "fresh" : "stale" }) -> TelemetryURLSessionUploader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.requests = []
        StubURLProtocol.answers = []
        return TelemetryURLSessionUploader(
            baseURL: URL(string: "https://api.example.test")!, session: URLSession(configuration: configuration), token: token,
            prepare: { $0.setValue("tag-1", forHTTPHeaderField: "X-Cmux-Build-Space") })
    }

    @Test func signedInPostsTheBearerAndTheBuildSpaceToTheTelemetryRoute() async throws {
        let uploader = uploader()
        let result = await uploader.upload(Data(#"{"version":1}"#.utf8), authenticated: true)
        #expect(result == .accepted(rejected: 0))
        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.url?.absoluteString == "https://api.example.test/v1/diagnostics/telemetry")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer stale")
        #expect(request.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "tag-1")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.httpBody == Data(#"{"version":1}"#.utf8))
    }

    @Test func signedOutSendsNoAuthorizationAndNeverAsksForAToken() async throws {
        let uploader = uploader(token: { _ in throw CancellationError() })
        let result = await uploader.upload(Data("{}".utf8), authenticated: false)
        #expect(result == .accepted(rejected: 0))
        #expect(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func aRejectedTokenIsRefreshedOnce() async throws {
        let uploader = uploader()
        StubURLProtocol.answers = [(401, "{}"), (202, #"{"accepted":1,"rejected":[{"id":"x","reason":"key"}]}"#)]
        let result = await uploader.upload(Data("{}".utf8), authenticated: true)
        #expect(result == .accepted(rejected: 1))
        #expect(StubURLProtocol.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer stale", "Bearer fresh"])
    }

    @Test func aTokenThatCannotBeReadRetriesRatherThanSendingAnonymously() async {
        let uploader = uploader(token: { _ in throw CancellationError() })
        #expect(await uploader.upload(Data("{}".utf8), authenticated: true) == .retry)
        #expect(StubURLProtocol.requests.isEmpty)
    }

    @Test func statusCodesMapToRefusedOrRetry() {
        for status in [400, 413, 422] { #expect(TelemetryURLSessionUploader.result(status: status, data: Data()) == .refused) }
        for status in [401, 404, 408, 429, 500, 502, 503] { #expect(TelemetryURLSessionUploader.result(status: status, data: Data()) == .retry) }
        #expect(TelemetryURLSessionUploader.result(status: 202, data: Data("not json".utf8)) == .accepted(rejected: 0))
    }

    @Test func theHealthReadCarriesNoBearerAndParsesTheDial() async throws {
        let uploader = uploader()
        StubURLProtocol.answers = [(200, #"{"ok":true,"telemetry":{"enabled":true,"sample_every":5}}"#)]
        let policy = await uploader.fetchPolicy()
        #expect(policy == TelemetryRemotePolicy(enabled: true, sampleEvery: 5))
        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.url?.path == "/v1/health")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        StubURLProtocol.answers = [(503, "")]
        #expect(await uploader.fetchPolicy() == nil)
    }
}
