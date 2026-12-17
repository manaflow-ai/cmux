import Foundation

/// The person's ways past a part of the walk without doing it: Skip step on every part (each Live Tour beat
/// and each stage after it), and the welcome screen's Import from cmux Classic and Skip to Terminal, which leave
/// the walk as Skip does. People felt rushed and boxed in by parts they could not get past (2026-12 feedback).
@MainActor
enum ImmersiveWaysOut {
    /// Skip step: the next Tour beat, or the next stage, with the current one's demo stopped and its gate ignored.
    /// Nothing moves while an import runs or the person answers a system prompt the step opened.
    static func skipStep(_ state: ImmersiveOnboardingState) {
        guard state.stage != .splash, state.classicImport.phase != .importing, !state.model.importer.isImporting,
              !state.model.handoff.isAwaiting else { return }
        state.onTrackAnalyticsEvent?("onboarding_cta_clicked", OnboardingAnalytics.ctaProps(stage: state.stage, action: "skip_step", activeCount: state.activeStages.count))
        state.sound.play(.interact)
        if state.stage == .tour {
            state.host?.stopTourDemos()
            if let nextBeat = TourBeat(rawValue: state.tourBeat.rawValue + 1) { return state.setTourBeat(nextBeat) }
        }
        state.recordBranchPointExposure(leaving: state.stage)
        if let next = state.nextActiveStage(after: state.stage) { state.goTo(stage: next) } else { state.finish(completed: true) }
    }

    /// The welcome screen's Import from cmux Classic or Skip to Terminal: onboarding closes as Skip does, and the
    /// choice runs once the window and the person's settings are theirs again (`ImmersiveWelcomeExit`).
    static func leave(_ state: ImmersiveOnboardingState, for intent: ImmersiveExitIntent) {
        guard state.classicImport.phase != .importing, intent != .skipClassic else { return }
        state.host?.requestAfterOnboarding(intent)
        state.finish(completed: false)
    }

    /// The Import step's cmux Classic row, checked unless the person unchecks it: shown (it reports its default once
    /// drawn) or toggled, it is the launch import's answer.
    static func wantClassicImport(_ state: ImmersiveOnboardingState, _ wanted: Bool) {
        guard state.classicImport.phase == .available else { return }
        state.classicImport.wanted = wanted
        state.host?.requestAfterOnboarding(wanted ? .importClassic : .skipClassic)
    }
}
