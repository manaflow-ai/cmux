extension CloudAgentCredentials {
    /// A Codex chat's move to the person's own machine (`vmKind` `owner`) when no ChatGPT login of theirs serves Cloud: the
    /// Set up Cloud refusal a start would show. The move then asks for the sign-in instead of moving the chat signed out
    /// (the machine's Codex would have no login) or with another agent's login (which the machine refuses). Nil otherwise.
    public func moveSignIn(vmKind: String, harness: String?) async -> CloudSetup.Refusal? {
        guard vmKind == "owner", CloudSetup.family(of: harness) == "codex",
              let refusal = await setup?.refusal(harness: harness, model: nil), refusal.family == "codex" else { return nil }
        return refusal
    }

    /// Starts the ChatGPT sign-in a ``moveSignIn(vmKind:harness:)`` refusal asks for: Continue with ChatGPT in place when
    /// this Mac has no ChatGPT login at all, else Settings > Cloud models, where a login that serves only this Mac is
    /// turned on for Cloud. Both make one connection for the account, which every machine's chats then use.
    public func startMoveSignIn(_ refusal: CloudSetup.Refusal, machine: String) async {
        if !refusal.localLogin, await setup?.connectInPlace?(.connectChatGPT) == true { return }
        setup?.connect(family: refusal.family, machine: machine)
    }
}
