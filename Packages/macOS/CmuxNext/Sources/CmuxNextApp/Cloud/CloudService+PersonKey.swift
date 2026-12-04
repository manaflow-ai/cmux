import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemonService
import CmuxNextRemote
import Foundation

/// cx-0q7o slices 2d (cx-psxg) and 2e (cx-kvmz): remote approvals for a Cloud machine. The app
/// restarts the machine's acpmux with a new person key of its own through the Cloud service, then
/// checks over a fresh nonce of its own that the new daemon run holds that key (`person-holds`).
/// Only then does the pane sign relayed allows for that run. The key goes only into that one
/// request's body stream (never argv, env, a file, a log or a retry); the Cloud service gives it
/// to the machine only as the stdin of `acp daemon start --person-key-fd 0` and keeps no copy
/// (#13742 D16 update 4: the service and the VM provider are trusted for key delivery).
///
/// Two routes, one verifier: a machine on the `/api/vm` link uses the web Cloud service
/// (`/api/vm/{id}/acpmux/...`); a machine on the Cloud app server link uses the cmux-next API
/// Worker directly with the person's session (`/v1/cloud/machines/{machine}/acpmux/...`), never
/// `apps-run`, the local daemon or a Cloud op.
extension CloudService {
    /// The keyed start and the person_holds check of one route.
    struct ApprovalsRoute {
        let keyedStart: (_ machine: String, _ keyLineLength: Int, _ writeKey: (OutputStream) -> Bool) async throws -> String
        let personHolds: (_ machine: String, _ nonce: String) async throws -> (instance: String, proof: String)
        let failure: (CloudAPIError) -> AgentPaneRemoteApprovals.Failure
    }

    /// Restarts `session`'s acpmux with a new key; nil on success, else what failed.
    func restartWithApprovals(_ session: CloudMachineSession) async -> AgentPaneRemoteApprovals.Failure? {
        await restartWithApprovals(machine: session.machineID, route: workerApprovalsRoute(), stillCurrent: approvalScopeFence(session))
    }
    func restartWithApprovals(machine: String) async -> AgentPaneRemoteApprovals.Failure? { await restartWithApprovals(machine: machine, route: workerApprovalsRoute(), stillCurrent: approvalScopeFence(nil)) } // a machine with no session yet (a warm spare)
    /// True while the signed-in account, its teardown epoch and `session` (when given) that started a keyed start are still current.
    private func approvalScopeFence(_ session: CloudMachineSession?) -> () -> Bool {
        let account = account, epoch = approvalScopeEpoch, hasSession = session != nil
        return { [weak self, weak session] in guard let self, self.auth.isSignedIn, self.account == account, self.approvalScopeEpoch == epoch else { return false }; return !hasSession || session?.isPermanentlyDisconnected == false }
    }

    /// Prepares a Cloud machine's acpmux for a new chat when the remote daemon has said that a
    /// keyed restart is safe, or when an older daemon's status shows it is idle. The shared
    /// preparation actor serializes starts per machine; a busy or failed machine quietly falls
    /// back to the unkeyed chat start so the user's Allow flow can show its normal restart notice; `proceed` and cancellation are checked right before the restart.
    func restartWithApprovalsIfIdle(_ session: CloudMachineSession, _ preparation: AgentPaneRemoteApprovals.Preparation, proceed: @escaping @MainActor @Sendable () -> Bool = { true }) async -> Bool {
        if spareReadiness.isKeyed(session.machineID, scope: account, instance: AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID)) { return true } // keyed ahead in this app run (a warm spare, CloudSpareReadiness): no status read, no restart
        return await RemoteApprovalPreparations.shared.prepare(machine: session.machineID, daemonSaidSafe: preparation == .daemonSaidSafe,
                                                        held: AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID) != nil, joinBudget: RemoteApprovalPreparations.startWait,
                                                        idle: { [machineAPI] in await RemoteApprovalPreparations.bounded(RemoteApprovalPreparations.startWait) { await RemoteAgentDaemonStatus.read(cloudMachine: session.machineID, api: machineAPI)?.idleForKeyedRestart } == true },
                                                        restart: { [self] in guard !Task.isCancelled, await proceed() else { return false }; return await restartWithApprovals(session) == nil })
    }

    /// The shared verifier: new key, keyed start, a fresh nonce, the proof checked against the key, bind (only while `stillCurrent`).
    func restartWithApprovals(machine: String, route: ApprovalsRoute, stillCurrent: @escaping () -> Bool) async -> AgentPaneRemoteApprovals.Failure? {
        AcpmuxRemotePersonKeys.shared.drop(machine: machine)
        guard let key = AcpmuxSecretKey() else { return .noRandomness }
        do {
            let instance = try await route.keyedStart(machine, AcpmuxSecretKey.lineLength) { key.writeLine(to: $0) }
            guard let nonce = AcpmuxSecretKey.newNonce() else { return .noRandomness }
            // The answer only a run that holds this key can give; the service relays it and
            // cannot make it.
            let held = try await route.personHolds(machine, nonce)
            guard held.instance == instance, key.holds(proof: held.proof, instance: instance, nonce: nonce) else {
                return .keyNotHeld
            }
            guard AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent) else { return .notSingleOwner }
            logger.info("remote approvals on for Cloud machine \(machine, privacy: .public)")
            return nil
        } catch let error as CloudAPIError {
            return route.failure(error)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// The API Worker with the person's Stack session; the team is the install token's team claim
    /// (the team whose CloudDO holds the app server's machines).
    private func workerApprovalsRoute() -> ApprovalsRoute {
        let auth = auth, identity = installIdentity
        let owner = CloudOwnerAPIClient(
            baseURL: FeedService.apiBaseURL(auth: auth),
            accessToken: { try await auth.tokens().access },
            teamID: { (try? await identity.installToken()).flatMap(MacInstallIdentity.team(ofToken:)) }, buildSpace: auth.configuration.buildSpace, machineIO: auth.machineIO
        )
        return ApprovalsRoute(
            keyedStart: { machine, length, write in try await owner.acpmuxKeyedStart(machine, keyLineLength: length, writeKey: write) },
            personHolds: { machine, nonce in try await owner.acpmuxPersonHolds(machine, nonce: nonce) },
            failure: { CloudStrings.approvalsFailure($0, text: CloudStrings.apiErrorText) }
        )
    }
}
