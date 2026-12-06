public import Foundation

/// Whether a launch shows the first-run onboarding (the immersive Splash and Tour). The only rule that decides it:
/// ``OnboardingWindowPresenter/showLaunchSteps(_:isFirstRun:forced:defaults:onboarding:)`` asks it and nothing
/// else opens onboarding at launch, so two onboardings never show on one first run.
public struct FirstRunOnboarding {
    public init() {}
    /// Set once this app channel's first-run onboarding was decided: shown on a first run, or the launch was an upgrade.
    public static let shownKey = "home.firstRun.onboardingShown"
    /// The flag of the removed Make cmux Yours sheet: a Mac that saw it has had its first-run onboarding.
    static let earlierShownKey = "home.firstRun.makeItYoursShown"

    /// True once, on a first run that is no capture build or showcase (`.none`); marks it decided when asked.
    /// An upgrade (`isFirstRun` false) marks it and never shows it.
    public static func claim(isFirstRun: Bool, steps: OnboardingWindowPresenter.LaunchSteps, defaults: UserDefaults = .standard) -> Bool {
        guard steps != .none, !defaults.bool(forKey: shownKey), !defaults.bool(forKey: earlierShownKey) else { return false }
        defaults.set(true, forKey: shownKey)
        return isFirstRun
    }
}
