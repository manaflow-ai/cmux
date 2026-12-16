import Foundation

extension OnboardingPageState {
    @MainActor // The card's and the immersive Agents stage's rows (`ops.ts` `AgentsState`).
    static func agents(
        _ model: AgentsStepModel, _ images: OnboardingPageImages,
        immersiveSignIn: ((OnboardingAgent) -> Bool)? = nil
    ) -> Agents {
        func include(_ agent: OnboardingAgent) -> Bool {
            immersiveSignIn == nil || agent.id.lowercased() != "github-copilot"
        }
        let installed = model.agents.filter(include).map { agent in
            let connected = immersiveSignIn?(agent) == true
            return AgentRow(id: agent.id, name: agent.name, auth: connected ? "signedIn" : agent.auth.rawValue,
                            offersSignIn: !connected && agent.offersSignIn, problem: agent.problem,
                            icon: images.agent(agent, source: model.source), install: nil)
        }
        let installable = model.installable.filter(include).map { agent in
            AgentRow(id: agent.id, name: agent.name, auth: agent.auth.rawValue, offersSignIn: false, problem: nil,
                     icon: images.agent(agent, source: model.source), install: install(model.installs[agent.id], page: agent.installPage))
        }
        return Agents(rows: OnboardingAgent.claudeAndCodexFirst(installed) { $0.id } + OnboardingAgent.claudeAndCodexFirst(installable) { $0.id }, loaded: model.loaded, signingIn: model.signingIn, signInFailed: model.signInFailed)
    }

    nonisolated static func install(_ install: AgentsStepModel.Install?, page: URL?) -> Install {
        switch install {
        case nil: Install(state: "idle", message: nil, vendorURL: page?.absoluteString)
        case .installing: Install(state: "installing", message: nil, vendorURL: page?.absoluteString)
        case .failed(let message): Install(state: "failed", message: message, vendorURL: page?.absoluteString)
        }
    }
}
