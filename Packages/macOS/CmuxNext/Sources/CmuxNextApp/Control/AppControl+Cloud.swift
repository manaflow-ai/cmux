import CmuxNextActions
import CmuxNextCloud
import Foundation
import CmuxNextControl
import CmuxNextSettings

// Account and Cloud machine state for the iOS dogfood launcher and agents:
// `auth.status` (signed in, email) and `cloud.machines`. Short main-actor
// reads of observable state; no network.
extension AppControl {
    func registerCloudMethods(_ services: AppServices) {
        service?.router.register([
            .mainActor("auth.status") { _ in
                let cloud = services.cloud
                let user = cloud.auth.user
                return .value(.object([
                    "signed_in": .bool(cloud.isSignedIn),
                    "restoring": .bool(cloud.auth.isRestoring),
                    "email": user?.primaryEmail.map(JSONValue.string) ?? .null,
                    // The old app's shape, read by the iOS dogfood launcher.
                    "user": user.map { .object(["id": .string($0.id), "email": $0.primaryEmail.map(JSONValue.string) ?? .null]) } ?? .null,
                    "user_id": user.map { .string($0.id) } ?? .null,
                    "team_id": cloud.auth.teamID.map(JSONValue.string) ?? .null,
                    "backend": .string(cloud.configuration.ownerAPIBaseURL().absoluteString),
                    "cloud_environment": cloud.configuration.runtimeSelection.map { .string($0.name) } ?? .null, "backend_label": cloud.configuration.runtimeSelection?.developerBackendLabel.map(JSONValue.string) ?? .null,
                    "client_config_source": cloud.configuration.runtimeSelection?.configSource.map(JSONValue.string) ?? .null,
                    "client_config_version": cloud.configuration.runtimeSelection?.clientConfigVersion.map { .number(Double($0)) } ?? .null,
                    "cloud_unavailable": cloud.unavailableReason.map(JSONValue.string) ?? .null,
                ]))
            },
            .mainActor("cloud.machines") { _ in
                if let refusal = ControlError.policyRefusal("cloud.machines", disabled: services.registry.disabledFeatures) { throw refusal }
                // The app keeps no machine list: "not loaded" sends the CLI to the server's, where "loaded" said there are none.
                return .value(.object(["machines": .array([]), "loaded": .bool(false), "creations": .array([]),
                                       "last_error": .null, "plan_id": services.machines.cloudLimits?.planId.map(JSONValue.string) ?? .null, "plan_read_error": services.cloud.planReadError.map(JSONValue.string) ?? .null]))
            },
            // `cmux automation --target cloud`, and `cmux app ls|versions` off a Cloud machine: as the signed-in person.
            .cloudRelay("cloud.automation", seconds: 30, disabledFeatures: { services.registry.disabledFeatures }, relay: CloudCLICall(cli: services.bundledCLI).automationRelay(signedIn: services.cloud.auth)),
            .cloudRelay("cloud.apps", seconds: 35, disabledFeatures: { services.registry.disabledFeatures }, relay: CloudCLICall(cli: services.bundledCLI).appsRelay(signedIn: services.cloud.auth)),
        ])
        registerCloudEnvironmentMethods(services)
        registerVMAgentKeyMethods(services)
        // `cmux auth token` (cmux-platform#111) and `cmux auth handoff`: methods in CmuxNextControl, Cloud calls in CmuxNextCloud and cmux-tui.
        let identity = services.cloud.installIdentity, origin = services.cloud.configuration.ownerAPIBaseURL(), auth = services.cloud.auth
        service?.router.register([ControlMethod.authToken(
            disabledFeatures: { services.registry.disabledFeatures }, isSignedIn: { services.cloud.isSignedIn },
            mint: { asked in
                do {
                    let token = try await asked.machineRoutes ? auth.machineRoutesAccessToken(identity: identity) : auth.accessToken(requested: asked.team, identity: identity)
                    return AuthTokenGrant(accessToken: token.accessToken, team: token.team, user: token.user, expiresAt: token.expiresAt, apiOrigin: origin)
                } catch let refused as CloudAccessToken.Refusal { throw AuthTokenRefusal(code: refused.failure.code, detail: refused.failure.detail, team: refused.team) }
            }),
        ] + ControlMethod.authHandoff(disabledFeatures: { services.registry.disabledFeatures }, relay: CloudCLICall(cli: services.bundledCLI).authHandoffRelay(signedIn: auth)))
        // Tagged DEV builds only (debug.* methods; a release build registers
        // none, and ControlRouter drops them too).
        #if DEBUG || CMUX_BENCH_HOOKS
        CaptureAuthControl().register(on: service?.router, remote: services.cmuxRemote.capture) { [weak services] prepare, leaseID, bundleID in if let leaseID, let bundleID, let auth = services?.cloud.auth { return await auth.captureAuthCleanup(phase: prepare ? .prepare : .cleanup, leaseID: leaseID, requestedBundleIdentifier: bundleID) }; return CaptureAuthCleanupResult.failure(.invalidLease) }
        service?.router.register([
            // Ends the Cloud session here without the app's sign-out (as an
            // expired or remote sign-out does), for the link's GUI proof.
            .async("debug.cloud.end_session") { [weak services] _ in
                guard let cloud = await MainActor.run(body: { services?.cloud }) else { return .null }
                await cloud.auth.signOut()
                return .object(["ended": .bool(true)])
            },
        ])
        #endif
    }
}

extension AppControl {
    /// The CLI has persisted Rust's validated selection; this only tears down native resources and relaunches.
    func registerCloudEnvironmentMethods(_ services: AppServices) {
        service?.router.register([
            .mainActor("cloud.environment.apply") { call in
                guard call.connection != .inProcess else {
                    throw ControlError.invalidParams("Apply a saved Cloud backend through the bundled CLI.")
                }
                guard let selected = services.cloud.configuration.runtimeSelection, selected.mutable,
                      call.params["bundle_id"]?.stringValue == Bundle.main.bundleIdentifier,
                      call.params["bundle_id"]?.stringValue == selected.bundleId,
                      let name = call.params["name"]?.stringValue,
                      let namespace = call.params["auth_namespace"]?.stringValue else {
                    throw ControlError.invalidParams("The Cloud environment does not belong to this mutable app bundle.")
                }
                let task = try services.cloudEnvironmentSwitch.apply(selected: selected, name: name, namespace: namespace,
                    bootstrap: CloudEnvironmentBootstrap(work: services.work), signOut: { await services.cloud.signOut() },
                    stopServices: { services.cloud.stop(); services.feed.stop(); services.iphone.stop() },
                    stopDaemon: { try await services.daemon.stopKeepingHosts() })
                // The CLI reads the acknowledgement then closes its connection. Quit only after
                // that EOF, so even a fast teardown cannot drop restart_scheduled's response.
                _ = ControlConnectionClosures.shared.add(call.connection) {
                    Task { @MainActor in
                        if (try? await task.value) == true { services.quit.requestQuit(.signal) }
                    }
                }
                return .followUp { [task] in
                    let scheduled = try await task.value
                    return .object(["restart_scheduled": .bool(scheduled), "name": .string(name)])
                }
            // timeout: remote sign-out/revocation may hang; report a saved selection that needs restart.
            }.withDeadline(.fixed(.seconds(120))),
        ])
    }
    static func nightlySessionConsent(launch: LaunchIdentity, auth: CloudAuth, dialog: @escaping SessionConsentResponder.Dialog) -> SessionConsentResponder? { SessionConsentResponder.forNightly(launch: launch, isProductionAuth: auth.configuration.isProductionAuth, nightly: { @MainActor () async -> SessionConsentResponder.Nightly in await auth.awaitRestored(); let c = auth.configuration; return SessionConsentResponder.Nightly(stackProjectID: c.stackProjectID, apiOrigin: c.apiBaseURL.absoluteString, authWebOrigin: c.authWebOrigin.absoluteString, signedIn: auth.isSignedIn, accountEmail: auth.user?.primaryEmail) }, dialog: dialog, mint: { (call: SessionConsentMintCall) async -> (status: Int, body: Data) in guard let tokens = try? await auth.tokens(), var origin = URLComponents(url: call.url, resolvingAgainstBaseURL: false) else { return (0, Data()) }; (origin.path, origin.query) = ("", nil); guard let url = origin.url, let ans = try? await InstallHTTPTransport(baseURL: url, buildSpace: auth.configuration.buildSpace, machineIO: auth.machineIO).post(call.url.path, json: call.body, bearer: tokens.access, headers: ["X-Stack-Refresh-Token": tokens.refresh]) else { return (0, Data()) }; return (ans.status, ans.body) }) }
}
