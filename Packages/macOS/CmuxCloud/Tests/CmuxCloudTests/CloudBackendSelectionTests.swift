import CMUXAuthCore
import CmuxAuthRuntime
@testable import CmuxCloud
import Foundation
import os
import Testing

@Suite("Cloud backend selection & diagnostics", .serialized)
struct CloudBackendSelectionTests {
    // MARK: - AuthEnvironment.cloudBackendOverride

    @Test("Release builds always return nil even when CMUX_CLOUD_BACKEND=v3 or v1 is set")
    func releaseBuildsIgnoreCloudBackendOverride() {
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "v3"],
            isDebugBuild: false
        ) == nil)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "v1"],
            isDebugBuild: false
        ) == nil)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "V3"],
            isDebugBuild: false
        ) == nil)
    }

    @Test("Debug builds parse v3 and v1 case-insensitively and fail closed on unknown values")
    func debugBuildsParseValidSelectionsAndRejectUnknownValues() {
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "v3"],
            isDebugBuild: true
        ) == .v3)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "V3"],
            isDebugBuild: true
        ) == .v3)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "  v3 \n"],
            isDebugBuild: true
        ) == .v3)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "v1"],
            isDebugBuild: true
        ) == .v1)
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: ["CMUX_CLOUD_BACKEND": "V1"],
            isDebugBuild: true
        ) == .v1)

        for invalid in ["", "   ", "v2", "v4", "cloud-v3", "true", "1", "v3;v1"] {
            #expect(AuthEnvironment.cloudBackendOverride(
                environment: ["CMUX_CLOUD_BACKEND": invalid],
                isDebugBuild: true
            ) == nil, "Expected invalid token '\(invalid)' to fail closed to nil")
        }
        #expect(AuthEnvironment.cloudBackendOverride(
            environment: [:],
            isDebugBuild: true
        ) == nil)
    }

    @Test("CMUX_CLOUD_BACKEND is allowlisted in Debug mergedRuntimeEnvironment without importing unknown keys")
    func debugRuntimeOverrideAllowlistsCloudBackend() {
        let merged = AuthEnvironment.mergedRuntimeEnvironment(
            environment: [
                "CMUX_CLOUD_BACKEND": "v1",
                "UNSAFE_KEY": "from-env",
            ],
            fileOverrides: [
                "CMUX_CLOUD_BACKEND": " v3 ",
                "UNSAFE_KEY": "from-file",
            ]
        )
        #expect(merged["CMUX_CLOUD_BACKEND"] == "v3")
        #expect(merged["UNSAFE_KEY"] == "from-env")
    }

    // MARK: - Request header guard

    @Test("applyCloudBackendHeader attaches X-Cmux-Cloud-Backend only in Debug builds")
    func applyCloudBackendHeaderGuardsReleaseBuilds() {
        let url = URL(string: "http://localhost:7338/api/vm")!

        var releaseReq = URLRequest(url: url)
        VMClient.applyCloudBackendHeader(to: &releaseReq, selection: .v3, isDebugBuild: false)
        #expect(releaseReq.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)

        var debugV3Req = URLRequest(url: url)
        VMClient.applyCloudBackendHeader(to: &debugV3Req, selection: .v3, isDebugBuild: true)
        #expect(debugV3Req.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v3")

        var debugV1Req = URLRequest(url: url)
        VMClient.applyCloudBackendHeader(to: &debugV1Req, selection: .v1, isDebugBuild: true)
        #expect(debugV1Req.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v1")

        var debugNilReq = URLRequest(url: url)
        VMClient.applyCloudBackendHeader(to: &debugNilReq, selection: nil, isDebugBuild: true)
        #expect(debugNilReq.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)
    }

    // MARK: - CloudBackendDiagnosticState

    @Test("CloudBackendDiagnosticState parses resolved backend and cohort reason and ignores invalid responses")
    func diagnosticStateParsesAndPreservesValidSnapshots() {
        let state = CloudBackendDiagnosticState()
        #expect(state.latest == nil)
        #expect(state.resolvedBackend == nil)
        #expect(state.cohortReason == nil)

        let url = URL(string: "http://localhost:7338/api/vm")!
        let v3Response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "x-cmux-resolved-cloud-backend": "V3",
                "x-cmux-cloud-cohort-reason": "team_allowlist",
            ]
        )!
        let first = state.record(from: v3Response, requestedBackend: .v3, route: "/api/vm")
        #expect(first?.resolvedBackend == .v3)
        #expect(first?.cohortReason == "team_allowlist")
        #expect(first?.requestedBackend == .v3)
        #expect(first?.route == "/api/vm")
        #expect(first?.statusCode == 200)
        #expect(state.resolvedBackend == .v3)
        #expect(state.cohortReason == "team_allowlist")

        // Missing or invalid headers must not clobber the last valid observation.
        let missingHeaderResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        #expect(state.record(from: missingHeaderResponse, route: "/api/vm") == nil)
        #expect(state.resolvedBackend == .v3)

        let invalidHeaderResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["X-Cmux-Resolved-Cloud-Backend": "v99"]
        )!
        #expect(state.record(from: invalidHeaderResponse, route: "/api/vm") == nil)
        #expect(state.resolvedBackend == .v3)

        // Subsequent valid v1 fallback overwrites cleanly.
        let v1FallbackResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "X-Cmux-Resolved-Cloud-Backend": "v1",
                "X-Cmux-Cloud-Cohort-Reason": "unauthorized_header_ignored",
            ]
        )!
        let second = state.record(from: v1FallbackResponse, requestedBackend: .v3, route: "/api/vm")
        #expect(second?.resolvedBackend == .v1)
        #expect(second?.cohortReason == "unauthorized_header_ignored")
        #expect(state.resolvedBackend == .v1)

        state.reset()
        #expect(state.latest == nil)
    }

    // MARK: - End-to-end VMClient wiring

    @Test("VMClient injects X-Cmux-Cloud-Backend in Debug and records X-Cmux-Resolved-Cloud-Backend from responses")
    @MainActor
    func vmClientInjectsHeaderAndRecordsResolvedBackend() async throws {
        let suiteName = "CloudBackendSelectionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authClient = CloudBackendTestAuthClient()
        let auth = AuthCoordinator(
            client: authClient,
            sessionCache: CMUXAuthSessionCache(keyValueStore: defaults, key: "session"),
            userCache: CMUXAuthIdentityStore(keyValueStore: defaults, key: "user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: defaults, key: "team"),
            anchor: AuthPresentationContextProvider(),
            config: AuthConfig(environment: .development),
            launch: AuthLaunchOptions(
                clearAuthRequested: false,
                mockDataEnabled: false,
                environment: [:],
                includesDevAuth: false
            )
        )
        try await auth.signInWithPassword(email: "dev@example.test", password: "test-password")

        let session = CloudBackendStubURLProtocol.makeSession()
        defer { session.invalidateAndCancel() }

        let selectionBox = OSAllocatedUnfairLock<CloudBackendSelection?>(initialState: .v3)
        let diagnostics = CloudBackendDiagnosticState()
        let client = VMClient(
            session: session,
            auth: auth,
            resourceStats: VMResourceStatsStore(),
            checkpointRenames: CloudRenameCoordinator(),
            isCloudEnabled: { true },
            cloudBackendDiagnostics: diagnostics,
            cloudBackendOverrideProvider: { selectionBox.withLock { $0 } }
        )

        // 1. Debug override = .v3 -> sends X-Cmux-Cloud-Backend: v3 and records v3 response headers.
        CloudBackendStubURLProtocol.configure(
            statusCode: 200,
            headers: [
                "Content-Type": "application/json",
                "X-Cmux-Resolved-Cloud-Backend": "v3",
                "X-Cmux-Cloud-Cohort-Reason": "email_domain_allowlist",
            ],
            body: #"{"vms":[]}"#
        )
        _ = try await client.request("GET", path: "/api/vm/vm-42")
        let firstRequest = try #require(CloudBackendStubURLProtocol.lastRequest())
        #if DEBUG
        #expect(firstRequest.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v3")
        #expect(client.cloudBackendDiagnostics.latest?.requestedBackend == .v3)
        #else
        #expect(firstRequest.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)
        #expect(client.cloudBackendDiagnostics.latest?.requestedBackend == nil)
        #endif
        #expect(client.cloudBackendDiagnostics.resolvedBackend == .v3)
        #expect(client.cloudBackendDiagnostics.cohortReason == "email_domain_allowlist")
        #expect(client.cloudBackendDiagnostics.latest?.route == "/api/vm/{id}")
        #expect(client.cloudBackendDiagnostics.latest?.statusCode == 200)

        // 2. Debug override = .v1 -> sends X-Cmux-Cloud-Backend: v1 and records v1 response headers.
        selectionBox.withLock { $0 = .v1 }
        CloudBackendStubURLProtocol.configure(
            statusCode: 200,
            headers: [
                "Content-Type": "application/json",
                "X-Cmux-Resolved-Cloud-Backend": "v1",
                "X-Cmux-Cloud-Cohort-Reason": "header_override_v1",
            ],
            body: #"{"vms":[]}"#
        )
        _ = try await client.request("POST", path: "/api/vm", jsonBody: ["image": "base"])
        let secondRequest = try #require(CloudBackendStubURLProtocol.lastRequest())
        #if DEBUG
        #expect(secondRequest.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v1")
        #else
        #expect(secondRequest.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)
        #endif
        #expect(client.cloudBackendDiagnostics.resolvedBackend == .v1)
        #expect(client.cloudBackendDiagnostics.cohortReason == "header_override_v1")

        // 3. Debug override = nil -> omits X-Cmux-Cloud-Backend header completely.
        selectionBox.withLock { $0 = nil }
        CloudBackendStubURLProtocol.configure(
            statusCode: 200,
            headers: [
                "Content-Type": "application/json",
                "X-Cmux-Resolved-Cloud-Backend": "v1",
                "X-Cmux-Cloud-Cohort-Reason": "default_v1",
            ],
            body: #"{"vms":[]}"#
        )
        _ = try await client.request("POST", path: "/api/vm", jsonBody: ["image": "base"])
        let thirdRequest = try #require(CloudBackendStubURLProtocol.lastRequest())
        #expect(thirdRequest.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)
        #expect(client.cloudBackendDiagnostics.resolvedBackend == .v1)
        #expect(client.cloudBackendDiagnostics.cohortReason == "default_v1")
    }
}

private final class CloudBackendStubURLProtocol: URLProtocol, @unchecked Sendable {
    private struct StubState {
        var statusCode: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data("{}".utf8)
        var lastRequest: URLRequest?
    }

    private static let lock = OSAllocatedUnfairLock<StubState>(initialState: StubState())

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudBackendStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func configure(statusCode: Int, headers: [String: String], body: String) {
        lock.withLock { state in
            state.statusCode = statusCode
            state.headers = headers
            state.body = Data(body.utf8)
            state.lastRequest = nil
        }
    }

    static func lastRequest() -> URLRequest? {
        lock.withLock { $0.lastRequest }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let snapshot = Self.lock.withLock { state -> (Int, [String: String], Data) in
            state.lastRequest = request
            return (state.statusCode, state.headers, state.body)
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://localhost:7338/api/vm")!,
            statusCode: snapshot.0,
            httpVersion: nil,
            headerFields: snapshot.1
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: snapshot.2)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class CloudBackendTestAuthClient: AuthClient, @unchecked Sendable {
    private let signedIn = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let user = CMUXAuthUser(
        id: "user-cloud-backend-test",
        primaryEmail: "dev@example.test",
        displayName: "Cloud Dev"
    )
    private let teams = [CMUXAuthTeam(id: "team-cloud-backend-test", displayName: "Dev Team")]

    func accessToken() async -> String? { signedIn.withLock { $0 } ? "test-access-token" : nil }
    func resolvedAccessToken(forceRefresh: Bool) async throws -> String? { await accessToken() }
    func refreshToken() async -> String? { signedIn.withLock { $0 } ? "test-refresh-token" : nil }
    func forceRefreshAccessToken() async -> String? { await accessToken() }
    func currentUser(throwOnMissing: Bool) async throws -> CMUXAuthUser? { signedIn.withLock { $0 } ? user : nil }
    func listTeams() async throws -> [CMUXAuthTeam] { signedIn.withLock { $0 } ? teams : [] }
    func sendMagicLinkEmail(email: String, callbackURL: String) async throws -> String { "nonce" }
    func signInWithMagicLink(code: String) async throws { signedIn.withLock { $0 = true } }
    func signInWithCredential(email: String, password: String) async throws { signedIn.withLock { $0 = true } }
    func signInWithOAuth(provider: String, anchor: any AuthPresentationAnchoring) async throws { signedIn.withLock { $0 = true } }
    func storedAccessToken() async -> String? { await accessToken() }
    func clearLocalSession() async { signedIn.withLock { $0 = false } }
    func clearLocalSession(ifRefreshTokenMatches refreshToken: String) async { signedIn.withLock { $0 = false } }
    func revokeSession(accessToken: String?, refreshToken: String?) async throws {}
    func freshAccessToken(accessToken: String?, refreshToken: String) async -> String? { accessToken }
}
