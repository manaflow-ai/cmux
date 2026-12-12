import AppKit

/// The stage's own keys and the step dots' reach: ←/→ outside the Tour, and which stage a dot may open.
/// Here, not in `ImmersiveOnboardingController` (over its size cap).
extension ImmersiveOnboardingState {
    /// ← or → outside the Tour: one stage back or on. → only moves: it never starts the import (Return and
    /// the button do) and never ends the walk on the last card (its Continue does). A focused page field
    /// that answers arrows (the text-size slider) keeps them: false, the key goes on to the page.
    func arrowKey(forward: Bool) -> Bool {
        guard !pageFieldHasFocus else { return false }
        guard forward else {
            goBack()
            return true
        }
        switch stage {
        case .welcomeCard: break
        case .importData: if classicImport.phase != .importing { goToNextStage() }
        default: advance(respectGate: true)
        }
        return true
    }

    /// A step dot's `goTo`: only a stage already shown this walk.
    func allowsDotJump(to target: ImmersiveStage) -> Bool { seenStages.contains(target) }
}
