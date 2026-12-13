import CmuxNextPages
@testable import CmuxNextOnboarding
import CmuxNextSettings
import Foundation
import Testing

/// The immersive Agents stage answers the card's Agents ops under the card's rule (`OnboardingPageProvider`): an
/// Install, a Sign In or a link spends one click or key. Setup and account links yield the overlay before opening.
@MainActor
@Suite struct ImmersiveAgentsGestureTests {
    private static let scripted = PageCallContext(page: "cmux.onboarding.immersive")
    private static func clicked(_ event: TimeInterval) -> PageCallContext {
        PageCallContext(page: "cmux.onboarding.immersive", userGesture: true, gestureEvent: event)
    }

    private func agentsStage() -> (MockOnboardingServices, OnboardingHandoffRouter, ImmersiveOnboardingPageProvider) {
        let services = MockOnboardingServices()
        let state = ImmersiveOnboardingState(model: OnboardingModel(services: services, step: .agents), host: nil, showDevBar: false)
        state.stage = .agents
        return (services, state.model.handoff, ImmersiveOnboardingPageProvider(state: state, surface: .overlay))
    }

    @Test func installSignInAndLinksRunOnlyOnTheirOwnClick() async throws {
        let (services, handoff, provider) = agentsStage()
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
        #expect(handoff.log == [.externalLink, .externalLink])
        await #expect(throws: PageError.self, "a link outside onboarding's setup and account pages") {
            _ = try await provider.call("cmux.onboarding.agents.openPage", params: ["url": "https://example.com"], context: Self.clicked(3))
        }
        #expect(handoff.log == [.externalLink, .externalLink])
        #expect(services.opened.map(\.absoluteString) == [guide, manage])
    }
}
