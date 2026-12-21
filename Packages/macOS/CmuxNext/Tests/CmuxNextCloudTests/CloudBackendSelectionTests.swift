import CMUXAuthCore
@testable import CmuxNextCloud
import Foundation
import Testing

@Suite struct CloudBackendSelectionTests {
    private func makeSelection(name: String, apiOrigin: String = "https://api.standin.invalid") throws -> CloudRuntimeSelection {
        let api = try #require(URL(string: apiOrigin))
        let auth = try #require(URL(string: "https://signin.standin.invalid"))
        let vm = try #require(URL(string: "https://vm.standin.invalid"))
        let platform = try #require(URL(string: "https://platform.standin.invalid"))
        let mobile = try #require(URL(string: "https://mobile.standin.invalid"))
        let hub = try #require(URL(string: "https://hub.standin.invalid"))
        let room = try #require(URL(string: "https://room.standin.invalid"))
        let share = try #require(URL(string: "https://share.standin.invalid"))
        let stack = try #require(URL(string: "https://stack.standin.invalid"))
        return CloudRuntimeSelection(
            name: name, apiOrigin: api, authWebOrigin: auth, vmOrigin: vm, platformOrigin: platform,
            mobileOrigin: mobile, deviceHubOrigin: hub, shareRoomOrigin: room, shareApiOrigin: share,
            stackOrigin: stack, stackProjectId: "project-fixture", stackClientKey: "client-key-fixture",
            bundleId: "com.cmuxterm.app.debug.next", mutable: name != "prod",
            authNamespace: "ns-\(name)", legacyStorage: false
        )
    }

    private func makeConfiguration(
        name: String = "dev",
        isDebugBuild: Bool = true
    ) throws -> (CloudConfiguration, CloudRuntimeSelection) {
        let selection = try makeSelection(name: name)
        let configuration = CloudConfiguration.from(
            selection: selection,
            bundleID: selection.bundleId,
            bundled: [:],
            process: [:],
            isDebugBuild: isDebugBuild
        )
        return (configuration, selection)
    }

    @Test func defaultEnvironmentLeavesCloudRoutingCompletelyUnchanged() throws {
        let (configuration, selection) = try makeConfiguration(name: "dev", isDebugBuild: true)
        let emptyEnv: [String: String] = [:]

        #expect(configuration.cloudBackendOverride(environment: emptyEnv) == nil)
        #expect(configuration.cloudVMClientBaseURL(environment: emptyEnv) == selection.apiOrigin)
        #expect(configuration.ownerAPIBaseURL(environment: emptyEnv) == selection.apiOrigin)
        #expect(
            CloudDaemon.cacheRouteKey(
                baseURL: selection.apiOrigin,
                backend: nil,
                isDebugBuild: true,
                isProductionAuth: false
            ) == "\(selection.apiOrigin.absoluteString)|default"
        )
    }

    @Test func debugNonProductionBuildOptsIntoV3BackendAndScopedBridgeURL() throws {
        let (configuration, selection) = try makeConfiguration(name: "dev", isDebugBuild: true)
        let bridgeURL = try #require(URL(string: "http://127.0.0.1:7338"))
        let env = [
            CloudBackendSelection.backendEnvVar: "  V3 \n",
            CloudBackendSelection.vmBridgeBaseURLEnvVar: "http://127.0.0.1:7338/",
        ]

        #expect(configuration.cloudBackendOverride(environment: env) == .v3)
        #expect(configuration.cloudVMClientBaseURL(environment: env) == bridgeURL)

        var request = URLRequest(url: bridgeURL.appending(path: "v1/cloud/machines/vm_test/exec"))
        let applied = CloudDaemon.applyCloudBackendHeader(
            to: &request,
            selection: .v3,
            isDebugBuild: true,
            isProductionAuth: false
        )
        #expect(applied == .v3)
        #expect(request.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v3")

        // Explicit per-request header is preserved in Debug non-production builds.
        var explicit = URLRequest(url: bridgeURL)
        explicit.setValue("v1", forHTTPHeaderField: CloudBackendSelection.requestHeader)
        let preserved = CloudDaemon.applyCloudBackendHeader(
            to: &explicit,
            selection: .v3,
            isDebugBuild: true,
            isProductionAuth: false
        )
        #expect(preserved == .v1)
        #expect(explicit.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == "v1")
        #expect(selection.apiOrigin != bridgeURL)
    }

    @Test func releaseAndProductionAuthAlwaysFailClosedAndIgnoreOverrides() throws {
        let fallback = try #require(URL(string: "https://api.standin.invalid"))
        let env = [
            CloudBackendSelection.backendEnvVar: "v3",
            CloudBackendSelection.vmBridgeBaseURLEnvVar: "http://127.0.0.1:7338",
        ]

        // Non-Debug (Release / Nightly / RC) fails closed even on non-prod auth.
        #expect(
            CloudConfiguration.resolvedCloudBackendOverride(
                environment: env,
                isDebugBuild: false,
                isProductionAuth: false
            ) == nil
        )
        #expect(
            CloudConfiguration.resolvedCloudVMClientBaseURL(
                environment: env,
                isDebugBuild: false,
                isProductionAuth: false,
                fallback: fallback
            ) == fallback
        )

        // Production auth fails closed even on Debug builds.
        let (prodDebugConfig, prodSelection) = try makeConfiguration(name: "prod", isDebugBuild: true)
        #expect(prodDebugConfig.isProductionAuth == true)
        #expect(prodDebugConfig.cloudBackendOverride(environment: env) == nil)
        #expect(prodDebugConfig.cloudVMClientBaseURL(environment: env) == prodSelection.apiOrigin)

        // Pre-existing override headers are stripped in Release and production-auth contexts.
        for (isDebug, isProd) in [(false, false), (true, true), (false, true)] {
            var request = URLRequest(url: fallback)
            request.setValue("v3", forHTTPHeaderField: CloudBackendSelection.requestHeader)
            let applied = CloudDaemon.applyCloudBackendHeader(
                to: &request,
                selection: .v3,
                isDebugBuild: isDebug,
                isProductionAuth: isProd
            )
            #expect(applied == nil)
            #expect(request.value(forHTTPHeaderField: CloudBackendSelection.requestHeader) == nil)
            #expect(
                CloudDaemon.cacheRouteKey(
                    baseURL: fallback,
                    backend: .v3,
                    isDebugBuild: isDebug,
                    isProductionAuth: isProd
                ) == "\(fallback.absoluteString)|default"
            )
        }
    }

    @Test func invalidBackendTokensAndUnsafeBridgeURLsFailClosedCleanly() throws {
        let fallback = try #require(URL(string: "https://api.standin.invalid"))

        for invalidBackend in ["", "   ", "v2", "v4", "staging", "v3\r\nX-Injected: 1", "default"] {
            #expect(CloudBackendSelection.parse(invalidBackend) == nil)
            #expect(
                CloudConfiguration.resolvedCloudBackendOverride(
                    environment: [CloudBackendSelection.backendEnvVar: invalidBackend],
                    isDebugBuild: true,
                    isProductionAuth: false
                ) == nil
            )
        }

        let unsafeBridgeURLs = [
            "",
            "   ",
            "not-a-url",
            "ftp://127.0.0.1:7338",
            "http://remote.standin.invalid:7338",
            "https://user:pass@bridge.standin.invalid",
            "http://127.0.0.1:7338?token=secret",
            "http://127.0.0.1:7338#frag",
        ]
        for badURL in unsafeBridgeURLs {
            #expect(
                CloudConfiguration.resolvedCloudVMClientBaseURL(
                    environment: [CloudBackendSelection.vmBridgeBaseURLEnvVar: badURL],
                    isDebugBuild: true,
                    isProductionAuth: false,
                    fallback: fallback
                ) == fallback
            )
        }

        // Valid loopback HTTP and remote HTTPS bridge URLs succeed in Debug non-prod.
        for validURL in ["http://127.0.0.1:7338", "http://localhost:7338/", "https://v3-bridge.standin.invalid/"] {
            let resolved = CloudConfiguration.resolvedCloudVMClientBaseURL(
                environment: [CloudBackendSelection.vmBridgeBaseURLEnvVar: validURL],
                isDebugBuild: true,
                isProductionAuth: false,
                fallback: fallback
            )
            #expect(resolved != fallback)
            #expect(!resolved.absoluteString.hasSuffix("/"))
        }
    }

    @Test func nonVMClientsRemainUnaffectedByVMBridgeOverride() throws {
        let (configuration, selection) = try makeConfiguration(name: "dev", isDebugBuild: true)
        let env = [
            CloudBackendSelection.backendEnvVar: "v3",
            CloudBackendSelection.vmBridgeBaseURLEnvVar: "http://127.0.0.1:7338",
        ]

        // Only the scoped Cloud VM client URL changes.
        #expect(configuration.cloudVMClientBaseURL(environment: env).absoluteString == "http://127.0.0.1:7338")

        // All auth, account/billing, teams, platform, share, preview, and artifact endpoints stay canonical.
        #expect(configuration.ownerAPIBaseURL(environment: env) == selection.apiOrigin)
        #expect(configuration.relayAPIBaseURL(environment: env) == selection.platformOrigin)
        #expect(configuration.workspaceAPIBaseURL(environment: env) == selection.platformOrigin)
        #expect(configuration.shareAPIBaseURL(environment: env) == selection.shareApiOrigin)
        #expect(configuration.platformPreviewAPIBaseURL(environment: env) == selection.platformOrigin)
        #expect(configuration.artifactsAPIBaseURL(environment: env) == selection.platformOrigin)
        #expect(configuration.authWebOrigin == selection.authWebOrigin)
        #expect(configuration.stackBaseURL == selection.stackOrigin)
        #expect(
            CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL(environment: env), environment: env)
                == selection.apiOrigin.appending(path: CloudAccountAPI.mount)
        )
    }

    @Test func daemonForwardsCloudBackendAndRecordsResolvedDiagnosticsInActorState() async throws {
        let bridgeURL = try #require(URL(string: "http://127.0.0.1:7338"))
        let diagnostics = CloudBackendDiagnosticState()
        actor Recorder {
            var inputs: [Data] = []
            func append(_ input: Data) { inputs.append(input) }
        }
        let recorder = Recorder()

        var vmDaemon = CloudDaemon.workerMachines(
            baseURL: bridgeURL,
            accessToken: { "token" },
            teamID: { "team_test" },
            buildSpace: .nightly,
            cloudBackend: .v3,
            cloudBackendDiagnostics: diagnostics
        )
        vmDaemon.daemonCall = { input, _ in
            await recorder.append(input)
            return Data(
                #"{"ok":true,"body":{"ok":true},"cloud_backend_diagnostics":{"resolved_backend":"v3","cohort_reason":"header_override","status_code":200}}"#.utf8
            ) + Data("\n".utf8)
        }

        _ = try await vmDaemon.daemon("machine.setup_desktop", ["id": "vm_0123456789abcdefghij"], timeout: .seconds(5), auth: "worker")

        let capturedInputs = await recorder.inputs
        #expect(capturedInputs.count == 1)
        let captured = try #require(JSONSerialization.jsonObject(with: capturedInputs[0]) as? [String: Any])
        #expect(captured["api"] as? String == "http://127.0.0.1:7338")
        #expect(captured["cloud_backend"] as? String == "v3")

        let latest = await diagnostics.latest
        #expect(latest?.resolvedBackend == .v3)
        #expect(latest?.cohortReason == "header_override")
        #expect(latest?.requestedBackend == .v3)
        #expect(latest?.route == "cloud.machine.setup_desktop")
        #expect(latest?.statusCode == 200)

        // Missing or invalid response headers do not overwrite prior valid diagnostics.
        let url = try #require(URL(string: "http://127.0.0.1:7338/v1/cloud/machines"))
        let invalidResponse = try #require(
            HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [CloudBackendSelection.resolvedResponseHeader: "v99"]
            )
        )
        #expect(await diagnostics.record(from: invalidResponse) == nil)
        #expect(await diagnostics.resolvedBackend == .v3)

        // Valid HTTPURLResponse updates diagnostics cleanly and reset() clears it.
        let v1Response = try #require(
            HTTPURLResponse(
                url: url,
                statusCode: 202,
                httpVersion: nil,
                headerFields: [
                    CloudBackendSelection.resolvedResponseHeader: "V1",
                    CloudBackendSelection.cohortReasonResponseHeader: "  default_cohort  ",
                ]
            )
        )
        let recorded = await diagnostics.record(from: v1Response, requestedBackend: .v1, route: "/v1/cloud/machines")
        #expect(recorded?.resolvedBackend == .v1)
        #expect(recorded?.cohortReason == "default_cohort")
        #expect(recorded?.statusCode == 202)
        await diagnostics.reset()
        #expect(await diagnostics.latest == nil)
    }

    @Test func defaultWorkerDaemonOmitsCloudBackendKeyAndIsolatesCacheRouteKeys() async throws {
        let defaultURL = try #require(URL(string: "https://api.standin.invalid"))
        let bridgeURL = try #require(URL(string: "http://127.0.0.1:7338"))
        actor Recorder {
            var input: Data?
            func set(_ data: Data) { input = data }
        }
        let recorder = Recorder()

        var defaultDaemon = CloudDaemon.workerMachines(
            baseURL: defaultURL,
            accessToken: { "token" },
            teamID: { "team_test" },
            buildSpace: .nightly
        )
        defaultDaemon.daemonCall = { input, _ in
            await recorder.set(input)
            return Data(#"{"ok":true,"body":{"ok":true}}"#.utf8) + Data("\n".utf8)
        }
        _ = try await defaultDaemon.daemon("machine.setup_desktop", ["id": "vm_0123456789abcdefghij"], timeout: .seconds(5), auth: "worker")
        let capturedInput = try #require(await recorder.input)
        let captured = try #require(JSONSerialization.jsonObject(with: capturedInput) as? [String: Any])
        #expect(captured["api"] as? String == defaultURL.absoluteString)
        #expect(captured["cloud_backend"] == nil)

        let defaultKey = CloudDaemon.cacheRouteKey(baseURL: defaultURL, backend: nil, isDebugBuild: true, isProductionAuth: false)
        let v1Key = CloudDaemon.cacheRouteKey(baseURL: defaultURL, backend: .v1, isDebugBuild: true, isProductionAuth: false)
        let v3Key = CloudDaemon.cacheRouteKey(baseURL: defaultURL, backend: .v3, isDebugBuild: true, isProductionAuth: false)
        let bridgeV3Key = CloudDaemon.cacheRouteKey(baseURL: bridgeURL, backend: .v3, isDebugBuild: true, isProductionAuth: false)
        #expect(Set([defaultKey, v1Key, v3Key, bridgeV3Key]).count == 4)
    }
}
