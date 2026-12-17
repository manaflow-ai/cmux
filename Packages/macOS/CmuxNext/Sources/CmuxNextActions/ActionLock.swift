/// The action lock the first-launch onboarding walk sets (`ActionRegistry.onboardingActionAllowed`,
/// `setActionLock`), and the reason its refusal carries: a socket caller reads `data.reason`
/// `onboarding_open`, not a bare "disabled" it takes for a broken app.
public struct ActionLock {
    public init() {}
    /// The reason of a run the lock refuses while the onboarding walk is open.
    public nonisolated static let onboardingOpen = "onboarding_open"

    /// Why the lock refuses this run now, or nil when no lock is set or it allows the run. A
    /// refusal tells the lock's owner (`onOnboardingActionRejected`).
    @MainActor
    public static func reason(in registry: ActionRegistry, for id: ActionID, _ invocation: ActionInvocation) -> String? {
        guard let allowed = registry.onboardingActionAllowed else { return nil }
        let canonical = registry.canonicalID(for: id)
        guard !allowed(canonical, invocation) else { return nil }
        registry.onOnboardingActionRejected?(canonical, invocation)
        return onboardingOpen
    }
}
