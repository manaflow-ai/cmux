import CMUXAuthCore
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileChief

/// A dev build's cloud-api requests (HTTP, uploads to the Worker, and the `cmux.wire.v1` socket
/// upgrades of the Cloud Chief and the Mac replica) carry `X-Cmux-Build-Space`; a build without
/// one sends no such header, and a misconfigured dev build sends nothing. A presigned bucket upload never gets it.
@Suite(.serialized) struct ChiefCloudBuildSpaceTests {
    /// Records each request and answers with a scripted JSON body.
    final class Recorder: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var seen: [URLRequest] = []
        nonisolated(unsafe) static var reply = Data("{}".utf8)
        nonisolated(unsafe) static var status = 200
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let (status, body) = Self.lock.withLock {
                Self.seen.append(request)
                return (Self.status, Self.reply)
            }
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status,
                                           httpVersion: nil, headerFields: ["content-type": "application/json"])
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}

        static func take() -> [URLRequest] { lock.withLock { defer { seen = [] }; return seen } }
    }

    static func http(_ buildSpace: CMUXBuildSpace?) throws -> ChiefCloudHTTP {
        try http(state: buildSpace.map(CMUXBuildSpaceState.dev) ?? .nightly)
    }

    static func http(state buildSpace: CMUXBuildSpaceState) throws -> ChiefCloudHTTP {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Recorder.self]
        return ChiefCloudHTTP(base: try #require(URL(string: "https://cloud-api-staging.cmux.dev")),
                              accessToken: { _ in "token" }, session: URLSession(configuration: configuration),
                              buildSpace: buildSpace)
    }

    @Test func requestsCarryTheBuildSpace() throws {
        let http = try Self.http(CMUXBuildSpace(devTag: "My_Tag 2"))
        let request = try http.makeRequest("POST", "/v1/ops", token: "t", body: Data("{}".utf8), team: "team_1")
        #expect(request.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "dev:my-tag-2")
        #expect(request.value(forHTTPHeaderField: "x-cmux-team") == "team_1")
        let plain = try Self.http(nil).makeRequest("GET", "/v1/read", token: "t")
        #expect(plain.value(forHTTPHeaderField: "X-Cmux-Build-Space") == nil)
    }

    @Test func socketUpgradesCarryTheBuildSpace() throws {
        let url = try #require(URL(string: "wss://cloud-api-staging.cmux.dev/v1/wire/host/h"))
        let request = try Self.http(CMUXBuildSpace(devTag: "feat-x")).socketRequest(url, token: "t")
        #expect(request.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "dev:feat-x")
        #expect(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "cmux.wire.v1")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer t")
        let plain = try Self.http(nil).socketRequest(url, token: "t")
        #expect(plain.value(forHTTPHeaderField: "X-Cmux-Build-Space") == nil)
    }

    @Test func sendCarriesTheBuildSpaceOnTheWire() async throws {
        _ = Recorder.take()
        _ = try await Self.http(CMUXBuildSpace(devTag: "feat-x")).send("POST", "/v1/ops", body: Data("{}".utf8))
        _ = try await Self.http(nil).send("GET", "/v1/read")
        let seen = Recorder.take()
        #expect(seen.count == 2)
        #expect(seen.first?.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "dev:feat-x")
        #expect(seen.last?.value(forHTTPHeaderField: "X-Cmux-Build-Space") == nil)
    }

    @Test func onlyTheWorkersUploadsCarryTheBuildSpace() async throws {
        _ = Recorder.take()
        let http = try Self.http(CMUXBuildSpace(devTag: "feat-x"))
        let worker = try #require(URL(string: "https://cloud-api-staging.cmux.dev/v1/home/attachments/blob"))
        let bucket = try #require(URL(string: "https://bucket.example/obj?X-Amz-Signature=s"))
        _ = try await http.upload(worker, method: "PUT", headers: [:], body: Data("a".utf8), toWorker: true)
        _ = try await http.upload(bucket, method: "PUT", headers: [:], body: Data("a".utf8), toWorker: false)
        let seen = Recorder.take()
        #expect(seen.count == 2)
        #expect(seen.first?.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "dev:feat-x")
        #expect(seen.last?.value(forHTTPHeaderField: "X-Cmux-Build-Space") == nil)
    }

    /// No Cloud on the iPhone for now (CloudGate, Aziz 2026-12-03): no build has a Cloud config.
    @Test func noConfigWhileCloudIsRemoved() {
        #expect(!CloudGate.enabled)
        #expect(ChiefCloudConfig.current(environment: ["CMUX_MOBILE_CLOUD_API_BASE": "https://cloud-api-staging.cmux.dev"],
                                         buildSpace: CMUXBuildSpaceState(devBuild: true, devTag: "feat-x")) == nil)
    }

    @Test func theConfigCarriesTheBuildSpaceToItsClient() throws {
        try CloudGate.$enabled.withValue(true) { try configCarriesTheBuildSpace() }
    }

    private func configCarriesTheBuildSpace() throws {
        let space = CMUXBuildSpaceState(devBuild: true, devTag: "feat-x")
        let config = try #require(ChiefCloudConfig.current(environment: ["CMUX_MOBILE_CLOUD_API_BASE": "https://cloud-api-staging.cmux.dev"],
                                                           buildSpace: space))
        #expect(config.buildSpace == space)
        #expect(ChiefCloudConfig(baseURL: config.baseURL).buildSpace == .nightly)
    }

    #if DEBUG
    @MainActor
    @Test func discoveryNeedsNoPairedLinkAndNeverCreates() async throws {
        let source = ChiefSources(mac: ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock()),
                                  cloud: ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock()))
        source.userID = "owner"
        source.stackProjectID = "fixture"
        let team = try #require(source.cloudTeamID(stackTeamID: "shared"))
        let user = try #require(source.cloudUserID)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Recorder.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            Recorder.lock.withLock {
                Recorder.reply = Data("{}".utf8)
                Recorder.status = 200
            }
            _ = Recorder.take()
        }
        var http = ChiefCloudHTTP(base: CloudBackendOverride.developmentAPI,
                                  accessToken: { _ in "fixture" }, session: session)
        let tagged = CMUXBuildSpaceState(devBuild: true, devTag: "one")
        http.buildSpace = tagged
        source.http = http
        _ = Recorder.take()
        let disabled = try await source.discoverDevelopmentHome(stackTeamID: "shared")
        #expect(disabled == nil)
        #expect(Recorder.take().isEmpty)
        // The existing task-local test seam never changes the application gate.
        try await CloudGate.$enabled.withValue(true) {
            source.http = try Self.http(state: tagged) // A staging origin outside the dev allowlist.
            let wrongOrigin = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            #expect(wrongOrigin == nil)
            source.http = http
            let personal = try await source.discoverDevelopmentHome(stackTeamID: "personal-owner")
            #expect(personal == nil)
            source.http?.buildSpace = .nightly
            let nightly = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            #expect(nightly == nil)
            #expect(Recorder.take().isEmpty)
            source.http?.buildSpace = tagged
            let home = #"{"homeId":"home_12345678901234567890","homeEpoch":7}"#
            let body = #"{"home":\#(home),"homeAccess":{"kind":"dedicated-development-home-v1","mode":"command_only","user":"\#(user)","team":"\#(team)","space":"dev:one"}}"#
            Recorder.lock.withLock { Recorder.reply = Data(body.utf8) }
            let discovered = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            #expect(discovered?.homeID == "home_12345678901234567890")
            #expect(discovered?.epoch == 7)
            let requests = Recorder.take()
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/v1/cloud/v2/v1/cloud-v3/home")
            #expect(request.value(forHTTPHeaderField: "x-cmux-team") == team)
            #expect(request.value(forHTTPHeaderField: "x-cmux-build-space") == "dev:one")
            #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer fixture")
            Recorder.lock.withLock { Recorder.reply = Data(#"{"home":\#(home)}"#.utf8) }
            let ordinary = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            #expect(ordinary == nil)
            Recorder.lock.withLock { Recorder.reply = Data(body.replacingOccurrences(of: "command_only", with: "other").utf8) }
            await #expect(throws: AccountCloud.Failure.badReply) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            }
            Recorder.lock.withLock { Recorder.reply = Data(body.utf8) }
            source.http?.buildSpace = CMUXBuildSpaceState(devBuild: true, devTag: "two")
            await #expect(throws: AccountCloud.Failure.badReply) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            }
            source.http?.buildSpace = tagged
            source.userID = "different"
            await #expect(throws: AccountCloud.Failure.badReply) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            }
            source.userID = "owner"
            await #expect(throws: AccountCloud.Failure.badReply) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "other")
            }
            Recorder.lock.withLock { Recorder.status = 404 }
            let absent = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            #expect(absent == nil)
            Recorder.lock.withLock { Recorder.status = 403 }
            await #expect(throws: AccountCloud.Failure.self) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            }
            Recorder.lock.withLock { Recorder.status = 200 }
            // The transport returns a valid reply for the previous login after sign-out.
            source.http = ChiefCloudHTTP(base: http.base, accessToken: { _ in
                await source.stop()
                return "fixture"
            }, session: session, buildSpace: tagged)
            await #expect(throws: CancellationError.self) {
                _ = try await source.discoverDevelopmentHome(stackTeamID: "shared")
            }
            let subsequent = Recorder.take()
            #expect(subsequent.count == 8)
            #expect(subsequent.allSatisfy { $0.httpMethod == "GET" })
        }
    }
    #endif

    @Test func aMisconfiguredDevBuildSendsNothing() async throws {
        _ = Recorder.take()
        let http = try Self.http(state: .misconfiguredDev(reason: "it has no tag"))
        #expect(throws: CMUXBuildSpaceError.self) { _ = try http.makeRequest("GET", "/v1/read", token: "t") }
        let url = try #require(URL(string: "wss://cloud-api-staging.cmux.dev/v1/wire/host/h"))
        #expect(throws: CMUXBuildSpaceError.self) { _ = try http.socketRequest(url, token: "t") }
        await #expect(throws: CMUXBuildSpaceError.self) { _ = try await http.send("POST", "/v1/ops", body: Data("{}".utf8)) }
        let worker = try #require(URL(string: "https://cloud-api-staging.cmux.dev/v1/home/attachments/blob"))
        await #expect(throws: CMUXBuildSpaceError.self) {
            _ = try await http.upload(worker, method: "PUT", headers: [:], body: Data("a".utf8), toWorker: true)
        }
        #expect(Recorder.take().isEmpty)
    }
}
