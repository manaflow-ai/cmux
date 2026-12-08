import AppKit

/// The stage's own keys and the step dots' reach: the Dev bar's toggles, ←/→ outside the Tour, and which
/// stage a dot may open. Here, not in `ImmersiveOnboardingController` (over its size cap).
extension ImmersiveOnboardingState {
    /// The Dev button, the Dev bar and their keys (⌘⌥D, ⇧⌘D): a debug build, or a walk opened with the
    /// dev flag. A new person never sees them.
    public var devToolsAllowed: Bool {
        #if DEBUG
        true
        #else
        devFlag
        #endif
    }

    /// ⌘⌥D anywhere, or ⇧⌘D outside the Tour (in it ⇧⌘D is Split Down), toggles the Dev bar where dev
    /// tools are allowed. True: the key was the toggle and is used.
    func toggleDevBar(key: String?, modifiers mods: NSEvent.ModifierFlags) -> Bool {
        guard devToolsAllowed, key == "d", mods == [.command, .option] || (stage != .tour && mods == [.command, .shift]) else {
            return false
        }
        showDevBar.toggle()
        sound.play(.interact)
        return true
    }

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

    /// A step dot's `goTo`: only a stage already shown this walk. The Dev bar's buttons go anywhere.
    func allowsDotJump(to target: ImmersiveStage) -> Bool { showDevBar || seenStages.contains(target) }
}
