public import CmuxNextAgentIntegrations
public import CmuxNextDesign
public import Foundation
public import Observation

/// The tool window: one screen for one tool, Agents (first run), Import
/// from Browser or Computer Use setup (Lawrence 2026-10-09: no onboarding
/// window, no sequence). Work is async and cancellable; nothing here blocks the main
/// thread.
@MainActor
@Observable
public final class OnboardingModel {
    public enum Step: String, CaseIterable, Sendable {
        // Agents comes first at a first run. importData is the browser importer (Import from Browser).
        // makeItYours: a new person's one setup screen (how they work, density, background), cmux#48416.
        case agents, importData, computerUse, makeItYours
    }

    /// The tool this window shows; it never changes.
    public let step: Step
    /// The screens of this window: only `step`.
    public var steps: [Step] { [step] }
    public let importer: ImportStepModel
    public let computerUse: ComputerUseStepModel
    public let agents: AgentsStepModel
    public let makeItYours: MakeItYoursStepModel
    @ObservationIgnored public let services: any OnboardingServices
    /// The route every step's hand-off to another app, panel or permission alert takes: the steps
    /// call through services and sources wrapped by it (`OnboardingHandoffServices`).
    @ObservationIgnored public let handoff = OnboardingHandoffRouter()
    /// The Cloud and Pricing Wall screens' way to cmux.com (sign-in, a plan's checkout, the billing page):
    /// the services wrapped by ``handoff``, so the browser opens over the stage, never behind it.
    @ObservationIgnored public let account: any OnboardingServices
    /// Make cmux Yours' split, read once so a walk's start and end go to the same log.
    @ObservationIgnored private let walkSplit: (any IntroWalkSplitSource)?
    /// Set once the window ended, so a second close does not report twice.
    public private(set) var ended = false
    /// Make cmux Yours' bundle for this install, read when the step first shows (nil: no split source).
    public private(set) var walkBundle: String?
    /// The walk's screen index the page last reported (`screen` on its next or skip); logged with the end.
    public var walkScreen = 0
    /// The window asks to close (the controller observes this).
    public var onEnd: ((Bool) -> Void)?

    /// `choices`: Make cmux Yours' source, else the services' own. `clock` times the Computer Use done
    /// view's close (tests pass their own).
    public init(services: any OnboardingServices, step: Step, choices: (any FirstRunChoicesSource)? = nil,
                clock: any Clock<Duration> = ContinuousClock()) {
        self.services = services
        self.step = step
        walkSplit = step == .makeItYours ? services.introWalkSplit : nil
        let routed = OnboardingHandoffServices(services, router: handoff)
        account = routed
        importer = ImportStepModel(services: routed)
        computerUse = ComputerUseStepModel(source: routed.computerUsePermissions, clock: clock)
        agents = AgentsStepModel(source: routed.agentSignIns)
        makeItYours = MakeItYoursStepModel(source: choices ?? services.firstRunChoices)
        // The done view's time is up: the window closes as Done.
        computerUse.onFinished = { [weak self] in self?.finish(completed: true) }
    }

    /// The primary button: Find Browsers on the import step before a person
    /// asked for them, Import while it has a checked choice it has not run,
    /// else Done.
    public var primaryTitle: String {
        if step == .importData, importer.phase == .detecting { return OnboardingStrings.detecting }
        if step == .importData, importer.phase == .idle { return OnboardingStrings.findBrowsers }
        if step == .importData, importer.explainingAccess != nil { return OnboardingStrings.continueTitle }
        if step == .importData, importer.isConfirmingPasswords { return OnboardingStrings.beginImporting }
        if step == .importData, importer.canStart { return OnboardingStrings.importButton }
        if step == .agents || step == .makeItYours { return OnboardingStrings.continueTitle }
        return OnboardingStrings.done
    }

    /// The primary button. On the import step with a choice to run it
    /// starts the import and stays, so the rows show it; otherwise it ends
    /// the window (a running import keeps going in the background).
    public func next() {
        switch step {
        case .importData where importer.justStarted:
            return
        case .importData where importer.phase == .idle:
            importer.detect()
            return
        case .importData where importer.phase == .detecting:
            // Detection is already in flight. Do not let a slow privacy or
            // filesystem probe turn Return into an accidental Done action.
            return
        case .importData where importer.explainingAccess != nil:
            importer.continueAccess()
            return
        // Begin Importing; while Touch ID is up it waits, never ends the window.
        case .importData where importer.isConfirmingPasswords:
            if importer.canStart { importer.start() }
            return
        case .importData where importer.canStart:
            importer.start()
            return
        // Computer Use: Return is the window's one primary action: the next
        // row's Allow, Restart for a helper that did not answer, or Done.
        case .computerUse where !computerUse.allGranted:
            if computerUse.permissions.helperFailed { computerUse.restart() } else { computerUse.personAllowsNext() }
            return
        default:
            finish(completed: true)
        }
    }

    /// The footer's Skip: Skip Importing on the Keychain explainer, where it
    /// leaves without reading anything.
    public var skipTitle: String {
        step == .importData && importer.isConfirmingPasswords ? OnboardingStrings.skipImporting : OnboardingStrings.skip
    }

    /// The footer's Back: shown on the folder and Keychain explainers, off
    /// while the open panel or the Touch ID sheet is up.
    public var canGoBack: Bool {
        guard step == .importData else { return false }
        if importer.explainingAccess != nil { return !importer.requestingAccess }
        return importer.isConfirmingPasswords && !importer.authorizing
    }

    /// Whether the footer's primary action can run now. Browser detection is
    /// started as soon as the import tool opens, so its transient state must
    /// not offer a misleading Done action while the scan is still running.
    public var canAdvance: Bool {
        !(step == .importData && importer.phase == .detecting)
    }

    /// Back: from either explainer to the list, nothing read.
    public func goBack() {
        guard canGoBack else { return }
        if importer.explainingAccess != nil { importer.cancelAccess() } else { importer.backFromConsent() }
    }

    /// The bar over the explainers (`ImportStepModel.explainerProgress`); nil elsewhere.
    public var flowProgress: Double? { step == .importData ? importer.explainerProgress : nil }

    /// Skip (Escape): ends the window; a running import finishes. Skip
    /// Importing on the Keychain explainer reads nothing, even when Touch ID
    /// answers after the window is gone.
    public func skipStep() {
        if step == .importData, importer.isConfirmingPasswords { importer.backFromConsent() }
        // Make cmux Yours' Skip keeps the person's settings: the picks it made live are put back.
        if step == .makeItYours { makeItYours.revert() }
        finish(completed: false)
    }

    /// Starts the step's work. Opening Import from Browser is already an
    /// explicit request, so browser detection can begin immediately; the
    /// privacy prompt (when macOS needs one) still remains under the person's
    /// control.
    public func stepDidAppear() {
        switch step {
        case .importData: importer.detect()
        case .computerUse: computerUse.start()
        case .agents: agents.start()
        case .makeItYours:
            makeItYours.start()
            recordWalkStart()
        }
    }

    /// The walk's start, once per window, against this install's bundle.
    private func recordWalkStart() {
        guard walkBundle == nil, let split = walkSplit, let bundle = split.bundle() else { return }
        walkBundle = bundle
        split.record(bundle: bundle, ending: .started, screen: walkScreen)
    }

    /// The walk's end: Continue is completed; Skip, the close button and quit are skipped.
    private func recordWalkEnd(completed: Bool) {
        guard step == .makeItYours, let bundle = walkBundle else { return }
        walkSplit?.record(bundle: bundle, ending: completed ? .completed : .skipped, screen: walkScreen)
    }

    /// The window became key: back from an agent's sign-in, the Agents step reads again.
    public func windowBecameKey() {
        if step == .agents { agents.cameBack() }
    }

    /// The window closed without Skip or Done (the close button, quit):
    /// work stops.
    public func leave() {
        guard !ended else { return }
        ended = true
        recordWalkEnd(completed: false)
        computerUse.stop()
        importer.stopDetecting()
        agents.stop()
        makeItYours.stop()
    }

    public func finish(completed: Bool) {
        guard !ended else { return }
        ended = true
        recordWalkEnd(completed: completed)
        computerUse.stop()
        importer.stopDetecting()
        agents.stop()
        makeItYours.stop()
        onEnd?(completed)
    }
}
