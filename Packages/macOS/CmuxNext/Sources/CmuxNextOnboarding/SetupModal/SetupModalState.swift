public import AppKit
import CmuxNextBrowserImport
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation
public import Observation

/// Ordered essential setup steps in the separated in-window Checklist Rail Onboarding Modal.
public enum SetupModalStep: String, CaseIterable, Sendable, Identifiable {
    case workStyle
    case makeItYours
    case importData
    case mobileQR
    case permissions

    public var id: String { rawValue }
    public var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    public var next: SetupModalStep? {
        let idx = index + 1
        return idx < Self.allCases.count ? Self.allCases[idx] : nil
    }

    public var previous: SetupModalStep? {
        let idx = index - 1
        return idx >= 0 ? Self.allCases[idx] : nil
    }
}

/// Observable state machine for the standalone in-window Checklist Rail Onboarding Modal.
/// Completely decoupled from `ImmersiveOnboardingController` (Demo).
@MainActor
@Observable
public final class SetupModalState {
    public internal(set) var upgradingClassic = false
    /// Progress for the automatic Classic restore. It is shown in Lucas's welcome
    /// while that modal is open, then the native continuation panel takes over if
    /// the person dismisses the welcome before the restore finishes.
    public internal(set) var classicRestoreProgress: ClassicImportProgress?
    @ObservationIgnored var prepareClassicSetup: (@MainActor () async -> Void)?
    @ObservationIgnored var onSwitchToClassic: (@MainActor () async -> String?)?
    public private(set) var switchingToClassic = false
    public private(set) var classicMessage: String?
    public var step: SetupModalStep = .workStyle
    // A rapid sequence can end on the original value. Acknowledge the last
    // accepted click even when the coalesced settings snapshot looks unchanged.
    var appearanceOpID: String?
    public var visitedSteps: Set<SetupModalStep> = [.workStyle]
    public var confirmedSteps: Set<SetupModalStep> = []
    public var isPeekingWorkspace = false
    public var launchAtLogin = false
    /// Only Continue commits a card selection. Leaving the step drops its draft.
    public private(set) var pendingWorkStyle: WorkStyle?
    public var selectedWorkStyle: WorkStyle { pendingWorkStyle ?? model.makeItYours.choices.workStyle }
    public let mobileQRURL: String
    public private(set) var mobileQRDataURI: String?

    @ObservationIgnored public let model: OnboardingModel
    @ObservationIgnored let images = OnboardingPageImages()
    @ObservationIgnored private let qrGenerator = ImmersiveOnboardingQRCode()
    @ObservationIgnored private var liveBackgroundsTask: Task<Void, Never>?
    @ObservationIgnored private var didToggleLaunchAtLogin = false
    @ObservationIgnored public var onRequestClose: ((Bool) -> Void)?
    @ObservationIgnored public var onPeekChange: ((Bool) -> Void)?
    @ObservationIgnored var onFullDiskAccessHelp: ((URL?) -> Void)?

    public init(model: OnboardingModel, mobileQRURL: String? = nil) {
        self.model = model
        self.mobileQRURL = ImmersiveOnboardingQRCode.validatedURL(mobileQRURL)
        self.mobileQRDataURI = qrGenerator.dataURI(for: self.mobileQRURL)

        let images = self.images
        model.importer.excludeBlockedProfiles = true
        model.importer.browserFilter = { browser, appURL in
            browser.listsForBookmarks && !browser.isFoundOnDisk
                && images.installedBrowserURL(browser, appURL: appURL) != nil
        }
        LaunchAtLoginItem.readOffMain { [weak self] enabled in
            if let self, !self.didToggleLaunchAtLogin {
                self.launchAtLogin = enabled
            }
        }
    }

    public func beginSetup() async {
        guard upgradingClassic, !switchingToClassic else { return }
        await prepareClassicSetup?()
        guard upgradingClassic, !switchingToClassic else { return }
        prepareClassicSetup = nil
        upgradingClassic = false
        onSwitchToClassic = nil
        classicMessage = nil
        start()
    }

    func requestClassic() async {
        guard upgradingClassic, !switchingToClassic, let onSwitchToClassic else { return }
        switchingToClassic = true
        defer { switchingToClassic = false }
        classicMessage = await onSwitchToClassic()
    }

    public func start() {
        guard !upgradingClassic else { return }
        model.importer.detect()
        model.computerUse.start()
        model.makeItYours.start()
        liveBackgroundsTask?.cancel()
        // task-owner: renders dark poster thumbnails for living Metal shaders once on Setup Modal open; stop() cancels it.
        liveBackgroundsTask = Task { [weak self] in
            let live = await FirstRunChoicesSettingsSource.liveBackgrounds()
            guard let self, !Task.isCancelled, !live.isEmpty else { return }
            self.model.makeItYours.setSupplementalBackgrounds(live)
        }
    }

    public func stop() {
        onSwitchToClassic = nil
        guard !upgradingClassic else { return }
        liveBackgroundsTask?.cancel()
        liveBackgroundsTask = nil
        if model.importer.requestingAccess { model.importer.cancel() }
        model.importer.stopDetecting()
        model.computerUse.stop()
        model.makeItYours.stop()
    }

    public func windowBecameKey() {
        guard !upgradingClassic else { return }
        if step == .importData {
            onFullDiskAccessHelp?(nil)
            if model.importer.phase == .ready, model.importer.needsFullDiskAccess, !model.importer.requestingAccess {
                model.importer.redetect()
            }
        }
        model.windowBecameKey()
    }

    public func selectStep(_ target: SetupModalStep) {
        guard step != target else { return }
        if step == .importData { onFullDiskAccessHelp?(nil) }
        if step == .permissions, let pane = model.computerUse.helping {
            model.computerUse.helperLost(pane)
        }
        if target != .workStyle && target != .makeItYours && isPeekingWorkspace {
            setPeekingWorkspace(false)
        }
        pendingWorkStyle = nil
        step = target
        visitedSteps.insert(target)
        if target == .importData, model.importer.phase == .idle {
            model.importer.detect()
        }
    }

    public func setPeekingWorkspace(_ peeking: Bool) {
        let allowed = peeking && (step == .workStyle || step == .makeItYours)
        guard isPeekingWorkspace != allowed else { return }
        isPeekingWorkspace = allowed
        onPeekChange?(allowed)
    }

    public func isStepCompleted(_ target: SetupModalStep) -> Bool {
        if confirmedSteps.contains(target) { return true }
        switch target {
        case .importData:
            return model.importer.summary != nil || model.importer.isImporting
        case .mobileQR:
            return false
        case .permissions:
            return model.computerUse.allGranted
        case .workStyle:
            return false
        case .makeItYours:
            return false
        }
    }

    public var completedCount: Int {
        SetupModalStep.allCases.filter(isStepCompleted).count
    }

    public func toggleLaunchAtLogin() {
        didToggleLaunchAtLogin = true
        launchAtLogin.toggle()
        LaunchAtLoginItem.set(launchAtLogin)
    }

    public func openSafariFullDiskAccess() {
        guard step == .importData, !model.importer.isImporting,
              model.importer.sources.contains(where: { $0.browser == .safari && ($0.needsFullDiskAccess || $0.profiles.contains(where: \.needsFullDiskAccess)) }),
              let helper = model.services.safariImportHelperURL, helper != Bundle.main.bundleURL else { return }
        model.importer.openFullDiskAccessSettings()
        onFullDiskAccessHelp?(helper)
    }

    public func selectWorkStyle(_ style: WorkStyle) {
        guard step == .workStyle else { return }
        pendingWorkStyle = style
    }

    public func advancePrimary() {
        if step == .workStyle, let pendingWorkStyle {
            model.makeItYours.setWorkStyle(pendingWorkStyle)
        }
        if step == .importData {
            let importer = model.importer
            // Only the consent screen's explicit action can authorize passwords.
            guard !importer.requestingAccess, !importer.isConfirmingPasswords else { return }
            if importer.canStart && !importer.isImporting && importer.summary == nil {
                importer.start()
            }
            // start() can ask for consent or begin authentication before importing.
            // Keep the explanation and any authorization failure on screen.
            guard !importer.isConfirmingPasswords else { return }
        }
        confirmedSteps.insert(step)
        moveToNextOrFinish()
    }

    public func skipStep() {
        if step == .importData {
            if model.importer.isConfirmingPasswords {
                model.importer.skipPasswords()
                return
            }
        }
        moveToNextOrFinish()
    }

    public func goBack() {
        if step == .importData {
            if model.importer.isConfirmingPasswords {
                model.importer.backFromConsent()
                return
            }
        }
        if let prev = step.previous {
            selectStep(prev)
        }
    }

    public func dismiss(completed: Bool) {
        pendingWorkStyle = nil
        setPeekingWorkspace(false)
        onRequestClose?(completed)
    }

    private func moveToNextOrFinish() {
        if let next = step.next {
            selectStep(next)
        } else {
            dismiss(completed: true)
        }
    }
}
