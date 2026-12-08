import AppKit
@testable import CmuxNextOnboarding
import ServiceManagement
import Testing

/// A new person's walk (Leo: "by reading the code, i feel like you guys ought to be able to catch lots more
/// oddities and whatever with the first impressions type stuff"): the step dots never skip ahead, ←/→ leave a
/// focused field its keys and never end the walk, Launch at Login shows what macOS has, no Dev tools outside a
/// debug build or the dev flag, and the walk's sound starts quiet.
@MainActor @Suite(.serialized)
struct ImmersiveFirstImpressionsTests {
    private func walk(devFlag: Bool = false) -> ImmersiveOnboardingState {
        ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .importData), host: nil, showDevBar: devFlag)
    }

    @Test func stepDotsReachOnlyStagesAlreadySeen() {
        let state = walk()
        #expect(state.allowsDotJump(to: .splash))
        #expect(!state.allowsDotJump(to: .welcomeCard), "a dot on the first screen never jumps to the end")
        state.goTo(stage: .agents)
        #expect(state.seenStages == [.splash, .agents])
        #expect(state.allowsDotJump(to: .agents))
        #expect(!state.allowsDotJump(to: .permissions))
        state.goTo(stage: .splash)
        #expect(state.allowsDotJump(to: .agents), "back on Splash, Agents stays reachable")
        state.showDevBar = true
        #expect(state.allowsDotJump(to: .welcomeCard), "the Dev bar's buttons go anywhere")
    }

    @Test func arrowsNeverEndTheWalkOrStartTheImport() {
        let state = walk()
        state.goTo(stage: .welcomeCard)
        #expect(state.arrowKey(forward: true))
        #expect(state.stage == .welcomeCard, "→ on the last card waits for its Continue")
        state.goTo(stage: .importData)
        #expect(state.arrowKey(forward: true))
        #expect(state.stage == .personalize, "→ on Import moves on; it does not start the import")
    }

    @Test func aFocusedFieldKeepsItsArrows() {
        let state = walk()
        state.goTo(stage: .personalize)
        state.pageFieldHasFocus = true
        #expect(!state.arrowKey(forward: true))
        #expect(!state.arrowKey(forward: false))
        #expect(state.stage == .personalize, "the text-size slider takes ←/→, not the stage")
        state.pageFieldHasFocus = false
        #expect(state.arrowKey(forward: false))
        #expect(state.stage != .personalize)
    }

    @Test func launchAtLoginShowsOnOnlyWhenMacOSWillOpenCmux() {
        #expect(ImmersiveOnboardingState.launchesAtLogin(.enabled))
        #expect(!ImmersiveOnboardingState.launchesAtLogin(.notRegistered), "a refused registration shows Off")
        #expect(!ImmersiveOnboardingState.launchesAtLogin(.requiresApproval))
        #expect(!ImmersiveOnboardingState.launchesAtLogin(.notFound))
    }

    @Test func devToolsOnlyInADebugBuildOrWithTheDevFlag() {
        #expect(walk(devFlag: true).devToolsAllowed)
        #if DEBUG
        #expect(walk().devToolsAllowed)
        #else
        let state = walk()
        #expect(!state.devToolsAllowed)
        #expect(!state.toggleDevBar(key: "d", modifiers: [.command, .shift]), "⇧⌘D opens no Dev bar for a new person")
        #expect(!state.showDevBar)
        #endif
        let dev = walk(devFlag: true) // opened with the flag: the bar starts open
        #expect(dev.toggleDevBar(key: "d", modifiers: [.command, .option]))
        #expect(!dev.showDevBar)
        dev.goTo(stage: .tour)
        #expect(!dev.toggleDevBar(key: "d", modifiers: [.command, .shift]), "in the Tour ⇧⌘D is Split Down")
    }

    @Test func theWalksSoundStartsQuiet() {
        #expect(OnboardingSoundEngine.volume <= 0.3)
    }
}
