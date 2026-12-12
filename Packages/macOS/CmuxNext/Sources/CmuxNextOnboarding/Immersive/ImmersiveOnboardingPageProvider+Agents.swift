import CmuxNextPages
import CmuxNextSettings
import Foundation

extension ImmersiveOnboardingPageProvider {
    /// The card's Agents ops, which the shared list sends (`ops.ts` `OPS.signIn`, `OPS.install`, `OPS.accountsRun`,
    /// and its links): only on the Agents stage, and only on the person's own click or key (``spendGesture(_:_:)``),
    /// as the card's `OnboardingPageProvider`. A sign-in's follow-ups (`OnboardingSignIn.followUps`: polling a
    /// started sign-in) need none. Nil for any other op.
    func agentsCall(_ op: String, _ params: JSONValue, context: PageCallContext) async throws -> JSONValue? {
        let agents = state.model.agents
        switch op {
        case "cmux.onboarding.agents.signIn", "cmux.onboarding.agents.install":
            guard state.stage == .agents else { throw PageError.invalidParams("\(op) is the Agents stage's") }
            guard let id = params["id"]?.stringValue, !id.isEmpty else { throw PageError.invalidParams("id is required") }
            try spendGesture(op, context)
            state.sound.play(.interact)
            if op.hasSuffix(".signIn") { agents.signIn(id) } else { agents.install(id) }
            return [:]
        case "cmux.onboarding.agents.openPage":
            // A link in the list (a vendor's setup guide, the sign-in card's Manage): a web page, in another app, so
            // the stage steps aside for it first (the hand-off route's external link). A refusal reaches the page.
            guard state.stage == .agents else { throw PageError.invalidParams("\(op) is the Agents stage's") }
            guard let raw = params["url"]?.stringValue, let url = URL(string: raw),
                  url.scheme?.lowercased() == "https" || OnboardingAgent.installPages.values.contains(url)
            else { throw PageError.invalidParams("not a web page") }
            try spendGesture(op, context)
            state.model.handoff.begin(.externalLink)
            state.model.services.openExternal(url)
            return [:]
        case OnboardingSignIn.op:
            guard state.stage == .agents, let signIn = agents.source?.onboardingSignIn else { throw PageError.unknownOp(op) }
            let action = params["action"]?.stringValue ?? ""
            if !OnboardingSignIn.followUps.contains(action) { try spendGesture(action.isEmpty ? op : action, context) }
            return try await signIn.forward(params)
        default:
            return nil
        }
    }
}
