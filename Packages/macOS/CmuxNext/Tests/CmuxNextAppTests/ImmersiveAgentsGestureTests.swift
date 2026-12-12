import CmuxNextPages
@testable import CmuxNextOnboarding
import CmuxNextSettings
import Foundation
import Testing

/// The immersive Agents stage answers the card's Agents ops under the card's rule (`OnboardingPageProvider`): an
/// Install, a Sign In or a link runs only on the person's own click or key, one op per click, and a link is any web
/// page in the list (the sign-in card's Manage too), never dropped without a word (review of manaflow-ai/cmux#77041).
@MainActor
@Suite struct ImmersiveAgentsGestureTests {
    private static let scripted = PageCallContext(page: "cmux.onboarding.immersive")
    private static func clicked(_ event: TimeInterval) -> PageCallContext {
        PageCallContext(page: "cmux.onboarding.immersive", userGesture: true, gestureEvent: event)
    }

    private func agentsStage() -> (MockOnboardingServices, ImmersiveOnboardingPageProvider) {
        let services = MockOnboardingServices()
        let state = ImmersiveOnboardingState(model: OnboardingModel(services: services, step: .agents), host: nil, showDevBar: false)
        state.stage = .agents
        return (services, ImmersiveOnboardingPageProvider(state: state, surface: .overlay))
    }

    @Test func installSignInAndLinksRunOnlyOnTheirOwnClick() async throws {
        let (services, provider) = agentsStage()
        let guide = "https://docs.anthropic.com/en/docs/claude-code/setup"
        let manage = "https://chatgpt.com/settings/usage"
        let ops: [(String, JSONValue)] = [
            ("cmux.onboarding.agents.install", ["id": "claude"]),
            ("cmux.onboarding.agents.signIn", ["id": "claude"]),
            ("cmux.onboarding.agents.openPage", ["url": .string(guide)]),
        ]
        for (op, params) in ops {
            await #expect(throws: PageError.self, "\(op) with no click") {
                _ = try await provider.call(op, params: params, context: Self.scripted)
            }
        }
        #expect(services.opened.isEmpty, "nothing the page sends on its own opens a page")
        _ = try await provider.call("cmux.onboarding.agents.openPage", params: ["url": .string(guide)], context: Self.clicked(1))
        await #expect(throws: PageError.self, "one click runs one op") {
            _ = try await provider.call("cmux.onboarding.agents.install", params: ["id": "claude"], context: Self.clicked(1))
        }
        _ = try await provider.call("cmux.onboarding.agents.openPage", params: ["url": .string(manage)], context: Self.clicked(2))
        #expect(services.opened.map { $0.absoluteString } == [guide, manage])
        await #expect(throws: PageError.self, "not a web page") {
            _ = try await provider.call("cmux.onboarding.agents.openPage", params: ["url": "file:///etc/hosts"], context: Self.clicked(3))
        }
    }
}
