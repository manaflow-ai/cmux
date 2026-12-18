public import CmuxNextCompat
public import Foundation

/// cmux 2.0's onboarding (the immersive walk, ``ImmersiveOnboardingController``) at a person's first launch of 2.0,
/// once per channel (Austin 2026-12-06: "no matter what, if they are onto cmux v2.0 we will need them to go through
/// the onboarding for the first time"). It reads only its own key, which neither classic cmux nor an earlier cmux
/// NEXT build ever wrote, so an update from classic (same bundle id, same defaults), a fresh download and a NEXT
/// nightly that ran before all see it once. Classic's workspaces come over right after it ends (the launch's classic
/// migration waits for it: `WindowManager`'s launch steps).
///
/// A person updating from classic cmux never sees it (Austin 2026-12-16: "for classic cmux users when they update we
/// should restore all of their settings and workspaces, skip the onboarding"): a launch that finds classic's saved
/// session (``classicSessionExists(in:)``) records a classic upgrade (``classicUpgradeKey``) and ends the walk unseen;
/// the launch then restores classic's workspaces and settings without asking, with terminal-first and classic's keys.
public struct FirstLaunchOnboarding {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// UserDefaults: set once the walk ended this channel, finished or skipped. Unset after a quit or crash
    /// mid-walk, so the next launch shows it again.
    public static let finishedKey = "onboarding.v2.finished"
    /// UserDefaults: set at the launch that found classic cmux's saved session before the walk ever ended on this
    /// channel. Kept, so a launch cut off before the restore finished still restores without asking.
    public static let classicUpgradeKey = "onboarding.v2.classicUpgrade"
    /// UserDefaults: set once the classic upgrade's restore ran to its end. Later classic saves (after a downgrade)
    /// are asked about again, as for anyone.
    public static let classicRestoredKey = "onboarding.v2.classicRestored"
    /// The last NEXT version that evaluated the Classic-upgrade gate. This keeps
    /// the import specific to the 1.x to 2.0 transition.
    private static let lastLaunchVersionKey = "onboarding.v2.lastLaunchVersion"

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
        /// This Mac ran classic cmux (``classicSessionExists(in:)``): an update from classic goes straight to the
        /// person's restored work, even with `--onboarding`.
        public var classicUser: Bool

        public init(finished: Bool, shipping: Bool, steps: OnboardingWindowPresenter.LaunchSteps, noActivate: Bool = false,
                    testWindow: Bool = false, relaunchBehind: Bool = false, secondCopy: Bool = false, screenReader: Bool = false,
                    classicUser: Bool = false) {
            (self.finished, self.shipping, self.steps) = (finished, shipping, steps)
            (self.noActivate, self.testWindow, self.relaunchBehind, self.secondCopy, self.screenReader) =
                (noActivate, testWindow, relaunchBehind, secondCopy, screenReader)
            self.classicUser = classicUser
        }
    }

    /// Whether this launch opens the walk.
    public static func opensAtLaunch(_ facts: Facts) -> Bool {
        guard !facts.finished, facts.steps != .none, !facts.classicUser else { return false }
        guard !facts.noActivate, !facts.testWindow, !facts.relaunchBehind, !facts.secondCopy, !facts.screenReader else { return false }
        return facts.shipping || facts.steps == .firstRun
    }

    public var isFinished: Bool { defaults.bool(forKey: Self.finishedKey) }

    /// Whether this channel's update from classic was recorded (``recordClassicUpgrade()``).
    public var isClassicUpgrade: Bool { defaults.bool(forKey: Self.classicUpgradeKey) }

    /// Whether this channel is an update from classic. Decided only before the walk ever ended here (a launch that
    /// finds classic's saved session in `classicSessions` records it, `--skip-onboarding` too), then remembered.
    public func classicUpgrade(steps: OnboardingWindowPresenter.LaunchSteps, classicSessions: URL?, currentVersion: String? = nil) -> Bool {
        let previousVersion = defaults.string(forKey: Self.lastLaunchVersionKey)
        let preTwoTransition = previousVersion.map(Self.isBeforeTwo) ?? true
        if !isFinished, preTwoTransition, let classicSessions, Self.classicSessionExists(in: classicSessions) {
            recordClassicUpgrade()
        }
        if let currentVersion, !currentVersion.isEmpty {
            defaults.set(currentVersion, forKey: Self.lastLaunchVersionKey)
        }
        return isClassicUpgrade
    }

    private static func isBeforeTwo(_ version: String) -> Bool {
        let core = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)[0]
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count >= 2 else { return true }
        if parts[0] < 2 { return true }
        if parts[0] > 2 || parts[1] > 0 { return false }
        return parts.count < 3 || (parts[2] == 0 && version.contains("-"))
    }

    /// Whether the classic upgrade's own restore is still to run: it brings classic's work over without asking.
    public var classicRestorePending: Bool { isClassicUpgrade && !defaults.bool(forKey: Self.classicRestoredKey) }

    /// The classic upgrade's restore ran to its end (``classicRestorePending`` turns false).
    public func recordClassicRestored() { defaults.set(true, forKey: Self.classicRestoredKey) }

    /// An update from classic: the walk ends unseen and later launches keep restoring classic without asking.
    public func recordClassicUpgrade() {
        defaults.set(true, forKey: Self.classicUpgradeKey)
        markFinished()
    }

    /// Classic's shipping channels, the ones whose saves the classic import reads (cmux-classic-import
    /// `source::CHANNELS`): a classic debug build's save is never restored, so it never makes an upgrade.
    public static let classicChannels = BuildIdentity.classicShippingChannels

    /// Whether classic cmux left a save the classic import reads in `directory`, classic's Application Support
    /// folder (``BuildStatePaths/classicSessionsDirectory(environment:)``): a channel's `session-<id>.json`, its
    /// `-previous` copy (classic quit with no window, or crashed mid-save), or an archive in `session-history/`.
    /// One or two directory reads.
    public static func classicSessionExists(in directory: URL) -> Bool {
        let names = allowBlocking(.firstLaunchClassicProbe) { try? FileManager.checked.contentsOfDirectory(atPath: directory.path) } ?? []
        let saves = Set(classicChannels.flatMap { ["session-\($0).json", "session-\($0)-previous.json"] })
        if names.contains(where: saves.contains) { return true }
        guard names.contains("session-history") else { return false }
        let history = directory.appending(path: "session-history", directoryHint: .isDirectory).path
        let archives = allowBlocking(.firstLaunchClassicProbe) { try? FileManager.checked.contentsOfDirectory(atPath: history) } ?? []
        // `session-<bundle>-<millis>-….json`, as the import reads them (`Finder::newest_archive`).
        return archives.contains { name in
            name.hasSuffix(".json") && classicChannels.contains { name.dropFirst("session-\($0)-".count).first?.isNumber == true && name.hasPrefix("session-\($0)-") }
        }
    }

    /// The walk ended (finished or skipped): later launches go straight to the person's work.
    public func markFinished() {
        defaults.set(true, forKey: Self.finishedKey)
    }
}
