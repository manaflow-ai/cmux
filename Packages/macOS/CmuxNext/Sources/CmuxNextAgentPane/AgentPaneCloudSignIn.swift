import CmuxNextCloud
import CmuxNextWakeups
import Foundation

extension AgentPaneModel {
    /// `cloud.signIn {key}`: signs the app's Cloud account in on the card's click (no browser when it
    /// already is, in another pane, window or Settings). The page owns the rest: the card's waiting
    /// state, the wait's deadline and its cancel (`webviews/src/agent-session/acpmux/cloudSignIn.ts`).
    func signInToCloud(key: String) async -> [String: Any] {
        guard onCloudSignIn != nil, !chatIsElsewhere, sessionId == nil else { return Self.unsupported("cloud.signIn") }
        guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        let generation = cloudSignInGeneration
        var signedIn = onCloudSignedIn?() == true
        if !signedIn, let signIn = onCloudSignIn {
            // One browser sign-in per pane: a click after a cancel, while that browser is still open,
            // waits on it again; a second `auth.signIn()` would end it and lose its progress.
            let browser = cloudSignInBrowser ?? Task { @MainActor in await signIn() }
            cloudSignInBrowser = browser
            signedIn = await browser.value
            if cloudSignInBrowser == browser { cloudSignInBrowser = nil }
        }
        guard signedIn else { return AgentPaneReply.failure(code: "not_signed_in", message: "Sign in to continue") }
        guard cloudSignInGeneration == generation else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        return AgentPaneReply.success(["signedIn": true])
    }

    /// `cloud.setUp {key?, action, family, machine?, environment?}`: runs the Set up Cloud card's or
    /// picker's action (Settings > Cloud > Cloud models or one-click sign-in) and waits for a
    /// connection serving `family`. `cloud.signInCancel` withdraws a keyed wait.
    func setUpCloud(key: String?, action: String, family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudSetUp, let way = CloudSetup.Action(rawValue: action),
              key == nil || (!chatIsElsewhere && sessionId == nil) else {
            return Self.unsupported("cloud.setUp")
        }
        guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        guard key != nil else {
            return await setUpCloudFromPicker { await onCloudSetUp(way, family, machine, environment) }
        }
        let generation = cloudSignInGeneration
        cloudSetUpWait?.cancel() // one wait per pane: a newer click replaces it
        let wait = Task { await onCloudSetUp(way, family, machine, environment) }
        cloudSetUpWait = wait
        let result = await wait.value
        let current = cloudSetUpWait == wait
        if current { cloudSetUpWait = nil }
        if current, let failed = Self.setUpFailure(result) { return failed }
        guard case .success = result, current, cloudSignInGeneration == generation else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        return AgentPaneReply.success(["ready": true])
    }

    /// Opens Settings > Cloud > Cloud models for the named family (`cloud.connect`).
    func connectCloud(family: String, machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudConnect, !chatIsElsewhere else { return Self.unsupported("cloud.connect") }
        guard transport.gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        onCloudConnect(family, machine, environment, nil)
        return AgentPaneReply.success()
    }

    /// Per-family model connection readiness (`cloud.setup.state`) for the Cloud composer and picker.
    func cloudSetupState(machine: String?, environment: String? = nil) async -> [String: Any] {
        guard let onCloudServed, !chatIsElsewhere else { return Self.unsupported("cloud.setup.state") }
        let state = await onCloudServed(machine, environment)
        let fields: [String: Any] = [
            "families": state.families,
            "runnableFamilies": Array(Set(CloudSetup.families).union(state.families.keys)).sorted(),
            "servedHarnesses": state.servedHarnesses,
            "pendingHarnesses": state.pendingHarnesses,
            "unavailableEndpointHarnesses": state.unavailableEndpointHarnesses,
            "reasons": state.reasons.mapValues(\.rawValue),
        ]
        return AgentPaneReply.success(fields)
    }

    /// The model picker's setup has its own bounded wait.
    private func setUpCloudFromPicker(_ run: @escaping @MainActor () async -> Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>) async -> [String: Any] {
        pickerSetUpWait?.cancel()
        let wait = Task { await run() }
        pickerSetUpWait = wait
        let deadline = DemandTimer(owner: "agent-pane-picker-cloud-set-up")
        deadline.schedule(after: Self.pickerSetUpLimit) { wait.cancel() }
        let result = await wait.value
        deadline.cancel()
        let current = pickerSetUpWait == wait
        if current { pickerSetUpWait = nil }
        if current, let failed = Self.setUpFailure(result) { return failed }
        guard current, !wait.isCancelled, case .success = result else {
            return AgentPaneReply.failure(code: "cloud_sign_in_cancelled", message: "cloud_sign_in_cancelled")
        }
        return AgentPaneReply.success(["ready": true])
    }

    /// A set up whose in-place sign-in failed: `cloud_setup_failed` with acpmux's code.
    static func setUpFailure(_ result: Result<CloudSetup.SetupCompletion, CloudSetup.SetUpEnd>) -> [String: Any]? {
        guard case .failure(.failed(let code)) = result else { return nil }
        return AgentPaneReply.failure(code: "cloud_setup_failed", message: code)
    }

    /// How long the picker's set up waits for a connection (`cloudSetup.ts` `CLOUD_SETUP_LIMIT_MS`).
    static let pickerSetUpLimit: Duration = .seconds(600)

    /// `cloud.signInCancel {expired?}`: cancels an in-flight `cloud.setUp` wait; an expired cancel
    /// also cancels the pane's browser sign-in so Sign in again opens a fresh attempt.
    func cancelCloudSignIn(expired: Bool) -> [String: Any] {
        cloudSignInGeneration += 1
        cloudSetUpWait?.cancel()
        cloudSetUpWait = nil
        if expired {
            cloudSignInBrowser?.cancel()
            cloudSignInBrowser = nil
        }
        return AgentPaneReply.success()
    }
}
