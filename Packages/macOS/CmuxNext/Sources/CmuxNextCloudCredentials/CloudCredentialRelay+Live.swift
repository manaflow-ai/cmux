public import CMUXAuthCore
public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

public nonisolated extension CloudCredentialRelay {
    /// One install-bound relay for the app provider (`cloud.plan.get`, `cmux billing usage`, environments, allotments).
    static func live(identity: MacInstallIdentity, baseURL: URL, buildSpace: CMUXBuildSpaceState, machineIO: CloudMachineIO?,
                     signedIn: @escaping @Sendable () async -> Bool,
                     allowedOps: @escaping @Sendable () async -> Set<String>,
                     carrierSocket: @escaping CarrierSocket = CloudCredentialRelay.noCarrier) -> CloudCredentialRelay {
        let transport = InstallHTTPTransport(baseURL: baseURL, buildSpace: buildSpace, machineIO: machineIO)
        let headers = identity.requestHeaders
        let backendOrigin = CloudCredentialRelay.normalizedOrigin(baseURL.absoluteString)
        return CloudCredentialRelay(
            post: { path, body, bearer in
                try await transport.post(path, json: body, bearer: bearer, headers: headers)
            },
            // Signed in but not bound yet (the first call of a launch): wait for the bind, well inside the relay's deadline.
            token: {
                if await signedIn() { return try await identity.installToken(awaitingBind: .seconds(8)) }
                return try await identity.installToken()
            },
            invalidate: { await identity.invalidate() },
            session: {
                guard await signedIn() else { return Session(signedIn: false, team: nil) }
                // Bill the install token's backend team, never the Stack team ID.
                let token = try? await identity.installToken()
                return Session(signedIn: true, team: token.flatMap(MacInstallIdentity.team(ofToken:)), backend: backendOrigin)
            },
            // The relay's own checks never mint: a relayed op mints once, in its `token` step.
            signedIn: signedIn,
            allowedOps: allowedOps,
            carrierSocket: carrierSocket,
            backendOrigin: backendOrigin,
            tokenTeam: MacInstallIdentity.team(ofToken:))
    }
}
