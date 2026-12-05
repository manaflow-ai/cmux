public import CmuxNextCloud

extension CloudMoveCLI.Preflight {
    /// A Move to Cloud's check before any update, copy or freeze: throws the machine's refusal; for a Codex chat moving to
    /// the person's own machine with no ChatGPT login for Cloud, starts that sign-in (once for the account, never per
    /// machine) and throws its Retry. Else answers the harness the move picks its login by (``harness(_:)``).
    @MainActor public func check(_ credentials: CloudAgentCredentials?, machine: String, harness fallback: String?) async throws -> String? {
        if let refusal { throw CloudMoveFailure(message: CloudMoveStrings.moveFailed(refusal)) }
        let picked = harness(fallback)
        if let credentials, let vmKind, let signIn = await credentials.moveSignIn(vmKind: vmKind, harness: picked) {
            await credentials.startMoveSignIn(signIn, machine: machine)
            throw CloudMoveFailure(message: CloudMoveStrings.chatGPTSignIn, retry: .move(machineID: machine))
        }
        return picked
    }
}
