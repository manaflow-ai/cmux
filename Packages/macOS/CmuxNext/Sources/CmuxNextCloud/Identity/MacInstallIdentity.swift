public import CMUXAuthCore
public import CmuxNextCompat
import CmuxNextDaemon
import CryptoKit
public import Foundation
import os

/// The Mac app's Cloud install principal (bead cx-wb5.64; identity spec D5):
/// an install key and a record per Stack user, registered as kind `mac` with
/// the mac grant (read, mutate-own, mutate-shared, cloud-link; never execute;
/// the server caps it) when the user signs in, then short-lived install
/// tokens minted from the key without the Stack session. Sign-out revokes the
/// install and forgets its key and record, so the next sign-in registers a
/// new install. The credential relay (cx-wb5.63) sends Cloud ops with these
/// tokens; a Stack bearer never leaves the app.
///
/// Every bind has a generation: a registration that is still in flight when
/// the user signs out (or another user signs in) never writes its record, so
/// nothing on disk can mint for it afterwards. Its install may stay on the
/// server, unusable (its key is rotated away).
public actor MacInstallIdentity {
    public enum Failure: Error, Equatable {
        /// No user is signed in.
        case signedOut
    }

    private let store: MacInstallStore
    private let transport: any InstallAuthTransport
    private let deviceName: String
    private let clientVersion: String?
    private let buildSpace: CMUXBuildSpaceState
    private var client: InstallAuthClient?
    private var user: String?
    private var generation: UInt64 = 0
    /// Set by ``signOut(stackUser:session:)`` until the session ends
    /// (``unbind()``): a late sign-in callback registers nothing.
    private var signingOut = false
    /// Callers of ``installToken(awaitingBind:)`` waiting for the first bind (or a drop) of this launch.
    private var bindWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.install")

    /// `buildSpace`: the build's cloud data space (``CloudConfiguration/buildSpace``): a tagged dev build's header is
    /// in ``requestHeaders``; a misconfigured dev build mints no install token (``installToken()`` throws).
    public init(store: MacInstallStore, transport: any InstallAuthTransport, deviceName: String, clientVersion: String?,
                buildSpace: CMUXBuildSpaceState = .nightly) {
        self.store = store
        self.transport = transport
        self.deviceName = deviceName
        self.clientVersion = clientVersion
        self.buildSpace = buildSpace
    }

    /// Factory for app install identities bound to `paths`, `configuration`, and `loginKeychain`.
    public static func appFactory(
        paths: CloudPaths,
        configuration: CloudConfiguration,
        loginKeychain: LoginKeychain,
        deviceName: String,
        clientVersion: String?,
        machineIO: CloudMachineIO?
    ) -> @Sendable (URL, String) -> MacInstallIdentity {
        { api, folder in
            MacInstallIdentity(
                store: .forApp(directory: paths.root.appendingPathComponent(folder, isDirectory: true),
                               service: "\(configuration.bundleID ?? "cmux").install-key\(configuration.runtimeSelection?.storageNamespace.map { "." + $0 } ?? "").\(api.host ?? "unknown")",
                               team: CodeSigningTeam.current(), isDebugBuild: configuration.isDebugBuild, loginKeychain: loginKeychain),
                transport: InstallHTTPTransport(baseURL: api, buildSpace: configuration.buildSpace, machineIO: machineIO),
                deviceName: deviceName, clientVersion: clientVersion, buildSpace: configuration.buildSpace)
        }
    }

    /// The user signed in: binds them and registers (or reuses) the install
    /// at once by minting one token, so a later relay call does not wait.
    public func signedIn(stackUser: String, session: @escaping InstallAuthClient.SessionToken) async throws {
        guard !signingOut else { throw Failure.signedOut }
        if user != stackUser || client == nil { bind(stackUser: stackUser, session: session) }
        _ = try await installToken()
    }

    /// The headers every install-token request carries (the client
    /// version, so the owner can refuse a too-old app, and a tagged dev
    /// build's `X-Cmux-Build-Space`). A misconfigured dev build has no header here, and never gets a token to send
    /// with these: ``installToken()`` refuses first.
    public nonisolated var requestHeaders: [String: String] {
        InstallAuthClient.headers(clientVersion: clientVersion).merging(buildSpace.space?.headers ?? [:]) { $1 }
    }

    /// The `team` claim of an install token (the owner's own token over
    /// TLS; read for consistency, never trusted as a credential). Nil when
    /// the token is not a JWT with a team (Rust's `identity::claims`).
    public nonisolated static func team(ofToken token: String) -> String? {
        struct Claims: Decodable { var team: String? }
        return CloudStartCore().call("cloud_identity_token", ["token": token], as: Claims.self)?.team
    }

    /// The backend team of ``installToken()`` (``team(ofToken:)``): the install's own team, where the app makes its Cloud
    /// machines. Nil when there is no token or it names no team.
    public func installTeam() async -> String? {
        (try? await installToken()).flatMap(Self.team(ofToken:))
    }

    /// A valid install token for the signed-in user. A misconfigured dev build gets none (``CMUXBuildSpaceError``):
    /// a token already held would otherwise reach nightly's data through every install-token caller (the relay,
    /// the feed, `cmux link`, the host replica).
    public func installToken() async throws -> String {
        try buildSpace.check()
        guard let client else { throw Failure.signedOut }
        return try await client.installToken()
    }

    /// ``installToken()`` for a caller that knows the app is signed in: when the user is not bound yet (the first
    /// Cloud call of a launch can come before the restored session reaches ``signedIn(stackUser:session:)``; Leo's
    /// NIGHTLY logged `install token mint failed: signedOut` on a relaunch), it waits up to `wait` for the bind
    /// instead of answering signed out.
    public func installToken(awaitingBind wait: Duration) async throws -> String {
        if client == nil, !signingOut {
            let id = UUID()
            await withCheckedContinuation { continuation in
                bindWaiters[id] = continuation
                // task-owner: one bounded wait per waiter; the bind, a drop or this deadline resumes it once.
                Task { [weak self] in
                    // wakeup-allow: the one deadline of this wait; it ends earlier when a bind wakes the waiter.
                    try? await Task.sleep(for: wait)
                    await self?.wake(id)
                }
            }
        }
        return try await installToken()
    }

    /// How many ``installToken(awaitingBind:)`` callers wait for a bind now.
    var pendingBindWaiters: Int { bindWaiters.count }

    private func wake(_ id: UUID) { bindWaiters.removeValue(forKey: id)?.resume() }

    private func wakeAll() {
        let waiters = bindWaiters
        bindWaiters = [:]
        for waiter in waiters.values { waiter.resume() }
    }

    /// A fresh token for one backend team, using this install's existing signer and grant.
    /// The personal client stays bound to its own scope; team refusals never rotate its key.
    public func installToken(team: String) async throws -> String {
        try buildSpace.check()
        guard let client, let stackUser = user else { throw Failure.signedOut }
        let bound = generation
        _ = try await client.installToken()
        guard bound == generation, user == stackUser,
              let record = await client.currentRecord, let environment = await client.environment else { throw Failure.signedOut }
        let scoped = InstallAuthClient(
            transport: transport, signer: store.signer(for: stackUser), sessionToken: nil, stackUser: stackUser,
            deviceName: deviceName, clientVersion: clientVersion, record: record,
            profile: .mac, team: team, expectedEnvironment: environment)
        // In this task, so a caller that is cancelled (a superseded lend) stops the mint too.
        let token = try await scoped.installTokenInCallerTask()
        guard bound == generation, user == stackUser, await client.currentRecord == record else { throw Failure.signedOut }
        return token
    }

    /// The owner refused the current token (401): the next call mints again.
    public func invalidate() async { await client?.invalidate() }

    /// The registered install's id (`inst_…`), or nil before the first
    /// registration of the signed-in user. `cmux link` runs as this install.
    public func installID() async -> String? { await client?.currentRecord?.install }

    /// The signed-in Stack user, the registered install and the API's `ENVIRONMENT`, for a hand proof
    /// (docs/chief-hands.md): mints a token first, which registers the install and learns the
    /// environment from the server's challenge.
    func proofContext() async throws -> (user: String, install: String, environment: String) {
        _ = try await installToken()
        guard let client, let user, let record = await client.currentRecord,
              let environment = await client.environment else { throw Failure.signedOut }
        return (user, record.install, environment)
    }

    /// ES256 by the signed-in user's install key over `message`: raw `r || s`, base64url.
    func signWithInstallKey(_ message: String) async throws -> String {
        guard let user else { throw Failure.signedOut }
        return try await store.signer(for: user).sign(Data(message.utf8)).base64URLEncoded
    }

    /// The session ended without a sign-out here (expired, or signed out
    /// elsewhere): stop minting. The key and record stay, so a sign-in of the
    /// same user reuses the install and a later sign-out can still revoke it.
    public func unbind() async {
        signingOut = false
        await drop()
    }

    /// Stops the bound client: no record write, no token from a mint in flight.
    private func drop() async {
        generation &+= 1
        let dropped = client
        client = nil
        user = nil
        wakeAll()
        await dropped?.reset()
    }

    /// Sign-out of `stackUser` (needs the Stack session still): revokes the
    /// install on the server, also one stored by an earlier launch that this
    /// one never bound, then always rotates the user's key and forgets the
    /// record, so this Mac never mints for that install again, also when the
    /// revoke failed or a registration was still in flight. Until the session
    /// ends (``unbind()``) no sign-in registers.
    public func signOut(stackUser signedOutUser: String, session: @escaping InstallAuthClient.SessionToken) async {
        signingOut = true
        await drop()
        let client = InstallAuthClient(
            transport: transport, signer: store.signer(for: signedOutUser), sessionToken: session, stackUser: signedOutUser,
            deviceName: deviceName, clientVersion: clientVersion, record: store.record(for: signedOutUser), profile: .mac
        )
        do {
            try await client.revoke()
        } catch {
            logger.error("install revoke failed: \(String(describing: error), privacy: .public)")
        }
        await client.reset()
        store.saveRecord(nil, for: signedOutUser)
        do {
            try await store.signer(for: signedOutUser).rotate()
        } catch {
            logger.error("install key rotation failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func bind(stackUser: String, session: InstallAuthClient.SessionToken?) {
        generation &+= 1
        let bound = generation
        user = stackUser
        client = InstallAuthClient(
            transport: transport, signer: store.signer(for: stackUser), sessionToken: session, stackUser: stackUser,
            deviceName: deviceName, clientVersion: clientVersion, record: store.record(for: stackUser),
            profile: .mac, onRecord: { [weak self] record in await self?.recordChanged(record, for: stackUser, generation: bound) }
        )
        wakeAll()
    }

    private func recordChanged(_ record: InstallRecord?, for stackUser: String, generation bound: UInt64) {
        guard bound == generation else { return }
        store.saveRecord(record, for: stackUser)
    }
}

public extension ShareInstalls {
    /// Builds the app's share-room install registry anchored on `ownerIdentity` and `configuration`.
    static func forApp(
        paths: CloudPaths,
        configuration: CloudConfiguration,
        ownerIdentity: MacInstallIdentity,
        make: @escaping @Sendable (URL, String) -> MacInstallIdentity
    ) -> ShareInstalls {
        let ownerAPI = configuration.ownerAPIBaseURL(), shareAPI = configuration.shareAPIBaseURL()
        let shareDefault = shareAPI == ownerAPI ? ownerIdentity : make(shareAPI, "install-share")
        return ShareInstalls(root: paths.root, given: [(ownerAPI, ownerIdentity), (shareAPI, shareDefault)], fallback: shareDefault,
                             accepts: { configuration.acceptsShareAPI($0) }, make: make)
    }

    /// Mints a share-room owner install token for the currently restored user when `allowed` holds.
    func ownerToken(api: URL?, auth: CloudAuth, allowed: @MainActor () -> Bool) async -> String? {
        guard let stackUser = await auth.restoredUserID(), await MainActor.run(body: { allowed() }) else { return nil }
        let share = await identity(for: api)
        do {
            try await share.signedIn(stackUser: stackUser, session: { try await auth.tokens().access })
            let token = try await share.installToken()
            return await MainActor.run { auth.user?.id == stackUser ? token : nil }
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud").error("share owner token failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

public extension CloudDaemon {
    /// Worker API client wired to `auth`, `identity`, and `machineIO`.
    static func workerMachines(auth: CloudAuth, identity: MacInstallIdentity, machineIO: CloudMachineIO?) -> CloudDaemon {
        workerMachines(
            baseURL: auth.configuration.ownerAPIBaseURL(),
            accessToken: { try await auth.tokens().access },
            teamID: { (try? await identity.installToken()).flatMap(MacInstallIdentity.team(ofToken:)) },
            machineIO: machineIO,
            installToken: { try await identity.installToken() },
            buildSpace: auth.configuration.buildSpace
        )
    }
}
