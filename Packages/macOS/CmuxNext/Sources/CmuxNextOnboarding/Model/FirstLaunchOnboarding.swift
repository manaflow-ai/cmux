public import CmuxNextCompat
public import Foundation

/// The demo has its own explicit entry point. Automatic setup uses the main window.
public struct FirstLaunchOnboarding {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// What a launch should present automatically.
    public enum LaunchAction: Sendable, Equatable {
        case none
        case classicWelcome
        case setupModal
        case sidebarNotice
    }

    /// Legacy completion also covered the full-screen walk. Only the modal's own
    /// completion proves the person has seen the new work-style choice.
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

    private static let classicStartingWorkspaceKey = "onboarding.v2.classicStartingWorkspace"
    // Restoration can finish before a foreground window can show the welcome.
    private static let classicWelcomePendingKey = "onboarding.v2.classicWelcomePending"
    public static let demoFinishedKey = "onboarding.v2.demo.finished"
    public static let setupModalFinishedKey = "onboarding.v2.setupModal.finished"
    public static let freshInstallClaimedKey = "onboarding.v2.freshInstall"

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

    /// Use this channel’s existing v2 records before the upgrade check writes the new version.
    /// Copied settings alone do not make a new profile a returning one.
    public func hasPriorInstall(hasVersionRecord: Bool, savedSidebar: URL? = nil) -> Bool {
        if isSetupModalFinished || isFinished || isClassicUpgrade { return true }
        if defaults.bool(forKey: Self.freshInstallClaimedKey) { return false }
        return hasVersionRecord || isDemoFinished || defaults.string(forKey: Self.lastLaunchVersionKey) != nil
            || defaults.bool(forKey: OnboardingWindowPresenter.historyShownKey)
            || defaults.bool(forKey: OnboardingWindowPresenter.agentsShownKey)
            || defaults.bool(forKey: OnboardingWindowPresenter.firstChatOpenedKey)
            || defaults.string(forKey: FirstRunSetup.stateKey) != nil
            || Self.hasSavedFile(savedSidebar)
    }

    // Probe only metadata on first contact, before recording a launch version.
    private static func hasSavedFile(_ file: URL?) -> Bool {
        guard let file else { return false }
        return allowBlocking(.firstLaunchClassicProbe) { FileManager.checked.fileExists(atPath: file.path) }
    }

    public struct Facts: Sendable {
        public var finished: Bool
        public var shipping: Bool
        public var steps: OnboardingWindowPresenter.LaunchSteps
        public var hasExistingInstall = false
        public var noActivate = false
        public var testWindow = false
        public var relaunchBehind = false
        public var secondCopy = false
        public var screenReader = false

        public init(finished: Bool, shipping: Bool, steps: OnboardingWindowPresenter.LaunchSteps) {
            self.finished = finished
            self.shipping = shipping
            self.steps = steps
        }
    }

    public static func launchAction(_ facts: Facts) -> LaunchAction {
        guard !facts.finished, facts.steps != .none, !facts.noActivate, !facts.testWindow,
              !facts.relaunchBehind, !facts.secondCopy, !facts.screenReader else { return .none }
        if facts.steps == .firstRun { return .setupModal }
        guard facts.shipping else { return .none }
        return facts.hasExistingInstall ? .sidebarNotice : .setupModal
    }

    public static func resolveAtLaunch(
        build: BuildIdentity,
        steps: OnboardingWindowPresenter.LaunchSteps,
        hasExistingInstall: Bool,
        noActivate: Bool = false,
        testWindow: Bool = false,
        relaunchBehind: Bool = false,
        secondCopy: Bool = false,
        screenReader: Bool = false,
        defaults: UserDefaults = .standard,
        isDebugBuild: Bool = false
    ) -> LaunchAction {
        let store = FirstLaunchOnboarding(defaults: defaults)
        let shipping = isShippingChannel(build, isDebugBuild: isDebugBuild)
        var facts = Facts(finished: store.isSetupModalFinished, shipping: shipping, steps: steps)
        facts.hasExistingInstall = hasExistingInstall
        facts.noActivate = noActivate
        facts.testWindow = testWindow
        // A silent update can finish behind another app. Reserve its welcome
        // until the first window becomes key, without bringing cmux forward.
        facts.relaunchBehind = relaunchBehind && !store.classicWelcomePending
        facts.secondCopy = secondCopy
        facts.screenReader = screenReader
        if store.isClassicUpgrade {
            let action = launchAction(facts)
            guard shipping, action != .none else { return .none }
            if store.classicWelcomePending { return .classicWelcome }
            // Closing the welcome does not complete setup. Later defers the
            // same sidebar offer until the next launch, including after a crash.
            return action == .sidebarNotice && !store.classicRestorePending ? .sidebarNotice : .none
        }
        // Preserve the initial classification if a background launch creates settings first.
        if shipping, !hasExistingInstall, !facts.finished, !secondCopy, !testWindow, steps == .standard {
            store.claimFreshInstall()
        }
        return launchAction(facts)
    }

    public var isFinished: Bool { defaults.bool(forKey: Self.finishedKey) }
    public var isDemoFinished: Bool { defaults.bool(forKey: Self.demoFinishedKey) }
    public var isSetupModalFinished: Bool { defaults.bool(forKey: Self.setupModalFinishedKey) }
    public var isFreshInstallClaimed: Bool { defaults.bool(forKey: Self.freshInstallClaimedKey) }

    /// Records that this channel began as a genuinely fresh install (Launch 1).
    public func claimFreshInstall() {
        defaults.set(true, forKey: Self.freshInstallClaimedKey)
    }

    /// Records that Demo ended (completed, skipped, closed via traffic light, or Cmd+Q).
    public func markDemoFinished() {
        defaults.set(true, forKey: Self.demoFinishedKey)
    }

    /// Records that the in-window Onboarding Modal ended (completed, skipped, or closed).
    public func markSetupModalFinished() {
        recordClassicWelcomeShown()
        defaults.removeObject(forKey: Self.freshInstallClaimedKey)
        defaults.set(true, forKey: Self.setupModalFinishedKey)
        defaults.set(true, forKey: Self.finishedKey)
    }

    public var classicWelcomePending: Bool { defaults.bool(forKey: Self.classicWelcomePendingKey) }

    public func recordClassicWelcomeShown() {
        // Preserve an explicit false after first paint, even if the app quits before dismissal.
        if classicWelcomePending { defaults.set(false, forKey: Self.classicWelcomePendingKey) }
    }

    /// Whether this channel's update from classic was recorded (``recordClassicUpgrade()``).
    public var isClassicUpgrade: Bool { defaults.bool(forKey: Self.classicUpgradeKey) }

    /// Read these signals before storing this launch's version. An earlier
    /// 2.0 beta or RC is already v2. A malformed record must not start a restore.
    public func returningV2(hasExistingInstall: Bool) -> Bool {
        if isClassicUpgrade || isFinished || isSetupModalFinished || isDemoFinished { return true }
        guard let version = defaults.string(forKey: Self.lastLaunchVersionKey) else { return hasExistingInstall }
        guard let major = Int(version.prefix { $0.isNumber }) else { return true }
        return major >= 2
    }

    /// Only a first launch or a pre-v2 upgrade can claim a Classic session.
    /// A previous claim survives a crash, even after Classic's files disappear.
    ///
    /// `classicSaved` is a launch's ``ClassicSaveProbe/found``; without it `classicSessions` is read here.
    public func classicUpgrade(steps: OnboardingWindowPresenter.LaunchSteps, classicSessions: URL?,
                               currentVersion: String? = nil, hasExistingInstall: Bool = false,
                               classicConfig: URL? = nil, classicSaved: Bool? = nil) -> Bool {
        if !returningV2(hasExistingInstall: hasExistingInstall) {
            // Classic can leave cmux.json for the daemon to import even with no saved windows.
            if (classicSaved ?? classicSessions.map { Self.classicSessionExists(in: $0) }) == true ||
                Self.hasSavedFile(classicConfig?.appending(path: "cmux.json", directoryHint: .notDirectory)) {
                recordClassicUpgrade()
            }
        }
        if let currentVersion, !currentVersion.isEmpty {
            defaults.set(currentVersion, forKey: Self.lastLaunchVersionKey)
        }
        return isClassicUpgrade
    }

    /// Whether the classic upgrade's own restore is still to run: it brings classic's work over without asking.
    public var classicRestorePending: Bool { isClassicUpgrade && !defaults.bool(forKey: Self.classicRestoredKey) }

    /// The classic upgrade's restore ran to its end (``classicRestorePending`` turns false).
    public func recordClassicRestored() {
        defaults.set(true, forKey: Self.classicRestoredKey)
        classicStartingWorkspace = nil
    }

    /// The empty workspace the update's launch opened, kept until the restore ends. A run closes it at its end, and the
    /// launch that finishes a cut-off run made none of its own, so this names the one to close (`HalfMadeWorkspace.recorded`).
    public var classicStartingWorkspace: String? {
        get { defaults.string(forKey: Self.classicStartingWorkspaceKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.classicStartingWorkspaceKey) }
    }

    /// An update from classic: the walk ends unseen and later launches keep restoring classic without asking.
    public func recordClassicUpgrade() {
        if !isClassicUpgrade && !isSetupModalFinished {
            defaults.set(true, forKey: Self.classicWelcomePendingKey)
        }
        defaults.set(true, forKey: Self.classicUpgradeKey)
        markFinished()
    }

    /// Classic's shipping channels, the ones whose saves the classic import reads (cmux-classic-import
    /// `source::CHANNELS`): a classic debug build's save is never restored, so it never makes an upgrade.
    public nonisolated static let classicChannels = BuildIdentity.classicShippingChannels

    /// Whether classic cmux left a save the classic import reads in `directory`, classic's Application Support
    /// folder (``BuildStatePaths/classicSessionsDirectory(environment:)``): a channel's `session-<id>.json`, its
    /// `-previous` copy (classic quit with no window, or crashed mid-save), or an archive in `session-history/`.
    /// One or two directory reads, so the launch runs it on a background lane (`CmuxNextApp.main`).
    public nonisolated static func classicSessionExists(in directory: URL) -> Bool {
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
