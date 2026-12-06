import CoreGraphics
import Testing
@testable import CmuxCommandPalette

@Suite("CommandPaletteDismissalPolicy")
struct CommandPaletteDismissalPolicyTests {
    private let outsideClick = CommandPaletteInteractionDismissal.pointer(
        CommandPalettePointerEvent(isInObservedWindow: true, locationInWindow: CGPoint(x: 4, y: 4))
    )

    @Test func thePaletteClosesOnEveryInteraction() {
        let policy = CommandPaletteDismissalPolicy.closesOnAnyInteraction
        #expect(policy.dismisses(.windowResignedKey))
        #expect(policy.dismisses(outsideClick))
        #expect(policy.dismisses(.mainMenuBeganTracking))
    }

    @Test func findWindowClosedForTheMenuBarGivesFocusBack() {
        // Menu tracking keeps the window key, so the terminal that had focus gets it back
        // before the menu runs, the way the palette does.
        #expect(CommandPaletteInteractionDismissal.mainMenuBeganTracking.restoresFindWindowFocus(windowIsKey: true))
        // A click puts focus where it lands, so find-window leaves focus alone.
        #expect(!outsideClick.restoresFindWindowFocus(windowIsKey: true))
        let clickInAnotherWindow = CommandPaletteInteractionDismissal.pointer(
            CommandPalettePointerEvent(isInObservedWindow: false, locationInWindow: CGPoint(x: 4, y: 4))
        )
        #expect(!clickInAnotherWindow.restoresFindWindowFocus(windowIsKey: true))
    }

    @Test func findWindowInAWindowThatIsNotKeyLeavesFocusAlone() {
        // The menu belongs to the key window, so find-window in another one closes and
        // leaves focus where it is.
        #expect(!CommandPaletteInteractionDismissal.mainMenuBeganTracking.restoresFindWindowFocus(windowIsKey: false))
    }

    @Test func aPanelThatStaysOpenAcrossKeyChangesStillClosesOnAClickOrTheMenu() {
        let policy = CommandPaletteDismissalPolicy.staysOpenAcrossKeyChanges
        #expect(!policy.dismisses(.windowResignedKey))
        #expect(policy.dismisses(outsideClick))
        #expect(policy.dismisses(.mainMenuBeganTracking))
    }
}
