/// Keeps background `ImportCookieSync` paused while immersive onboarding is active so previously
/// synced browsers cannot pop Keychain dialogs over the locked stage. Explicit browser imports
/// during onboarding still run `CookieImporter` directly; background sync resumes on exit when
/// the user's import and cookie-sync settings allow it.
@MainActor
public final class OnboardingCookieSyncGate {
    public private(set) var pausedBySetting = true
    public private(set) var heldForImmersive: Bool
    private var appliedPaused = true
    private var transitionTask: Task<Void, Never>?
    private let applyPaused: @MainActor (Bool) async -> Void

    public init(heldForImmersive: Bool = false, applyPaused: @escaping @MainActor (Bool) async -> Void) {
        self.heldForImmersive = heldForImmersive
        self.applyPaused = applyPaused
    }

    public var isPaused: Bool { pausedBySetting || heldForImmersive }

    public func setPausedBySetting(_ paused: Bool) async {
        pausedBySetting = paused
        sync()
        await transitionTask?.value
    }

    public func setHeldForImmersive(_ held: Bool) {
        heldForImmersive = held
        sync()
    }

    /// Awaits any in-flight pause/resume call (used by tests to observe settled transitions).
    func waitForTransitions() async {
        await transitionTask?.value
    }

    private func sync() {
        let target = isPaused
        guard target != appliedPaused else { return }
        appliedPaused = target
        let previous = transitionTask
        // task-owner: OnboardingCookieSyncGate.transitionTask serializes cookie-sync pause/resume calls
        transitionTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let paused = self.isPaused
            self.appliedPaused = paused
            await self.applyPaused(paused)
        }
    }
}
