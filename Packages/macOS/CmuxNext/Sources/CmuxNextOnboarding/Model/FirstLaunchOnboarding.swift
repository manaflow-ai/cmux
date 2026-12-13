public import CmuxNextCompat
public import Foundation

/// cmux 2.0's onboarding (the immersive walk, ``ImmersiveOnboardingController``) at a person's first launch of 2.0,
/// once per channel (Austin 2026-12-06: "no matter what, if they are onto cmux v2.0 we will need them to go through
/// the onboarding for the first time"). It reads only its own key, which neither classic cmux nor an earlier cmux
/// NEXT build ever wrote, so an update from classic (same bundle id, same defaults), a fresh download and a NEXT
/// nightly that ran before all see it once. Classic's workspaces come over right after it ends (the launch's classic
/// migration waits for it: `WindowManager`'s launch steps).
public struct FirstLaunchOnboarding {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// UserDefaults: set once the walk ended this channel, finished or skipped. Unset after a quit or crash
    /// mid-walk, so the next launch shows it again.
    public static let finishedKey = "onboarding.v2.finished"

    /// Whether `build` is a shipping channel that auto-opens cmux 2.0 onboarding on first launch.
    /// Any Debug compile (`isDebugBuild`), side instance (`*.side-*`), DEV/tagged build (`needsBuildSpace`, an extra
    /// shipped `CMUX_TAG` that alters `build.key`, or a non-shipping suffix), or unbundled identity returns `false`;
    /// onboarding remains accessible via the Command Palette (`Immersive Onboarding`) or `--onboarding`.
    public static func isShippingChannel(_ build: BuildIdentity, isDebugBuild: Bool = false) -> Bool {
        guard !isDebugBuild,
              let bundleID = build.bundleID,
              !build.needsBuildSpace,
              !OtherAppContainers.isSideInstance(bundleID: bundleID),
              build.key == bundleID else {
            return false
        }
        switch build.kind {
        case .release, .rc, .staging:
            return build.keepsAppNames
        case .nightly:
            return build.keepsAppNames || BuildIdentity.stableBundleIDs.contains(bundleID)
        case .dev, .unbundled:
            return false
        }
    }

    /// What a launch reads before it decides.
    public struct Facts: Sendable, Equatable {
        /// ``finishedKey`` is set.
        public var finished: Bool
        /// A shipping release, RC, staging or NIGHTLY bundle (``isShippingChannel(_:isDebugBuild:)``). DEV builds,
        /// Debug compiles, side instances (`cmux app try`, `side-instance.sh`), tagged builds, and unbundled processes
        /// stay off by default and get it only when asked (`steps == .firstRun`).
        public var shipping: Bool
        public var steps: OnboardingWindowPresenter.LaunchSteps
        /// Agent and background launches (`CMUX_NEXT_NO_ACTIVATE=1`), screenshot windows, an update relaunch that
        /// comes back behind the person's app, and a second copy beside a running one never take over the screen.
        public var noActivate: Bool
        public var testWindow: Bool
        public var relaunchBehind: Bool
        public var secondCopy: Bool
        /// VoiceOver on: the walk's WebKit pages cannot be pressed with it (manaflow-ai/cmux#37809), so the launch
        /// does not lock the screen behind it; a later launch without VoiceOver shows it.
        public var screenReader: Bool

        public init(finished: Bool, shipping: Bool, steps: OnboardingWindowPresenter.LaunchSteps, noActivate: Bool = false,
                    testWindow: Bool = false, relaunchBehind: Bool = false, secondCopy: Bool = false, screenReader: Bool = false) {
            (self.finished, self.shipping, self.steps) = (finished, shipping, steps)
            (self.noActivate, self.testWindow, self.relaunchBehind, self.secondCopy, self.screenReader) =
                (noActivate, testWindow, relaunchBehind, secondCopy, screenReader)
        }
    }

    /// Whether this launch opens the walk.
    public static func opensAtLaunch(_ facts: Facts) -> Bool {
        guard !facts.finished, facts.steps != .none else { return false }
        guard !facts.noActivate, !facts.testWindow, !facts.relaunchBehind, !facts.secondCopy, !facts.screenReader else { return false }
        return facts.shipping || facts.steps == .firstRun
    }

    public var isFinished: Bool { defaults.bool(forKey: Self.finishedKey) }

    /// The walk ended (finished or skipped): later launches go straight to the person's work.
    public func markFinished() {
        defaults.set(true, forKey: Self.finishedKey)
    }
}
