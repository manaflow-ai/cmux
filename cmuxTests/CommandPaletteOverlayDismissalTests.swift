import CmuxCommandPalette
import CoreGraphics
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Which interactions close each overlay shown in the command palette layer.
@Suite struct CommandPaletteOverlayDismissalTests {
    private let outsideClick = CommandPaletteInteractionDismissal.pointer(
        CommandPalettePointerEvent(isInObservedWindow: true, locationInWindow: CGPoint(x: 4, y: 4))
    )

    @Test func findWindowStaysOpenWhenItsWindowStopsBeingKey() {
        #expect(!CommandPaletteOverlayState.findTmuxWindow.dismissalPolicy.dismisses(.windowResignedKey))
    }

    @Test func thePaletteAndTheInboxStillCloseWhenTheirWindowStopsBeingKey() {
        #expect(CommandPaletteOverlayState.palette.dismissalPolicy.dismisses(.windowResignedKey))
        #expect(CommandPaletteOverlayState.agentInbox.dismissalPolicy.dismisses(.windowResignedKey))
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

    @Test func findWindowInAWindowThatIsNotKeyClosesForTheMenuBarWithoutTakingFocus() {
        // Every window sees the menu bar begin tracking. The menu belongs to the key
        // window, so find-window in another one closes and leaves focus where it is.
        #expect(CommandPaletteOverlayState.findTmuxWindow.dismissalPolicy.dismisses(.mainMenuBeganTracking))
        #expect(!CommandPaletteInteractionDismissal.mainMenuBeganTracking.restoresFindWindowFocus(windowIsKey: false))
    }

    @Test(arguments: [CommandPaletteOverlayState.palette, .agentInbox, .findTmuxWindow])
    func aClickOutsideOrTheMenuBarClosesEveryOverlay(state: CommandPaletteOverlayState) {
        #expect(state.dismissalPolicy.dismisses(outsideClick))
        #expect(state.dismissalPolicy.dismisses(.mainMenuBeganTracking))
    }
}
