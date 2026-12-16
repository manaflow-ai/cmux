#if DEBUG
import Foundation

/// CAMPAIGN ONLY: this file never goes into a pull request. It lets an app-campaign harness on a fleet Mac open the
/// helpers it built without a person's click on the approval card, in a DEV build launched with
/// `CMUX_NEXT_TEST_HELPER_APPROVALS=1`, whose approvals then live in memory only (never the Keychain).
extension RemoteLayerPanes {
    /// The build was launched for a test harness that adds helpers itself.
    public nonisolated static var testApprovalsEnabled: Bool {
        ProcessInfo.processInfo.environment["CMUX_NEXT_TEST_HELPER_APPROVALS"] == "1"
    }

    /// `debug.remote_layer {op: "approve", path}`: adds the helper at `path` as the person's Add would (the add lands
    /// a moment later; `remoteLayer.helpers.check` then says `added`). `{op: "card", answer: "declined"}` answers the
    /// card on screen with Not Now (it only ever declines). Refused without `CMUX_NEXT_TEST_HELPER_APPROVALS=1`.
    func debugTestApproval(_ params: [String: Any]) -> [String: Any] {
        guard Self.testApprovalsEnabled else {
            return ["error": "launch with CMUX_NEXT_TEST_HELPER_APPROVALS=1 to approve from a test", "code": "refused"]
        }
        if params["op"] as? String == "card" {
            let shown = prompt.shown?.signer.path
            prompt.answer(.declined)
            return ["declined": shown ?? NSNull()]
        }
        guard let raw = params["path"] as? String else { return ["error": "pass path", "code": "invalid_params"] }
        let path = (raw as NSString).expandingTildeInPath
        switch RemoteLayerCode.file(path) {
        case .failure(let problem):
            return ["error": problem.description, "code": "not_signed"]
        case .success(let code):
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let signer = code.signer
            // task-owner: one add per call; the harness waits for `helpers.check` to say added.
            Task { [approvals] in await approvals.add(signer, name: name) }
            return ["approving": path, "identifier": code.signer.identifier, "built_here": code.signer.builtHere]
        }
    }
}
#endif
