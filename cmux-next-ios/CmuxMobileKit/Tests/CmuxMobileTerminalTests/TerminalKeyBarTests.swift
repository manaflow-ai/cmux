import CmuxMobileDesign
import CoreGraphics
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// SPEC M1: the key bar's ctrl is a real modifier, from the composer too.
@Suite struct TerminalCtrlModifierTests {
    @Test func armedCtrlSendsTheControlKeyAndDisarms() {
        var router = TerminalInputRouter()
        router.tapSticky(.control, at: 10)
        let actions = router.composerKey("c")
        guard case .key(let press)? = actions?.first else {
            Issue.record("ctrl+c from the composer did not become a key event")
            return
        }
        #expect(press.mods.contains(.control))
        #expect(press.text == "c")
        #expect(actions?.count == 2)
        // Armed: one key, then off; the next letter stays in the composer.
        #expect(router.sticky.control == .off)
        #expect(router.composerKey("e") == nil)
    }

    @Test func nothingArmedLeavesTextToTheComposer() {
        var router = TerminalInputRouter()
        #expect(router.composerKey("h") == nil)
    }

    @Test func returnAndPastesStayInTheComposer() {
        var router = TerminalInputRouter()
        router.tapSticky(.control, at: 10)
        #expect(router.composerKey("\n") == nil)
        #expect(router.composerKey("hello") == nil)
        #expect(router.sticky.control != .off)
    }

    @Test func doubleTapLocksUntilTappedAgain() {
        var router = TerminalInputRouter()
        router.tapSticky(.control, at: 10)
        router.tapSticky(.control, at: 10.2)
        #expect(router.sticky.control == .locked)
        _ = router.composerKey("c")
        _ = router.composerKey("d")
        #expect(router.sticky.control == .locked)
        router.tapSticky(.control, at: 12)
        #expect(router.sticky.control == .off)
    }

    @Test func altSendsAnEscapePrefixedKey() {
        var router = TerminalInputRouter()
        router.tapSticky(.alternate, at: 1)
        guard case .key(let press)? = router.composerKey("b")?.first else {
            Issue.record("alt+b did not become a key event")
            return
        }
        #expect(press.mods.contains(.alternate))
        #expect(router.sticky.alternate == .off)
    }
}

/// Classic cmux iOS's ⌘ and ⇧ on the key row.
@Suite struct TerminalCommandShiftModifierTests {
    @Test func commandLeftAndRightAreLineStartAndEnd() {
        var router = TerminalInputRouter()
        router.tapSticky(.command, at: 1)
        guard case .key(let start)? = router.key(usage: TerminalHIDUsage.left).first else {
            Issue.record("⌘← sent no key")
            return
        }
        // ^A: the a key with Control, never a Command (super) key.
        #expect(start.mods == .control)
        #expect(start.text == "a")
        #expect(router.sticky.command == .off)
        router.tapSticky(.command, at: 2)
        guard case .key(let end)? = router.key(usage: TerminalHIDUsage.right).first else {
            Issue.record("⌘→ sent no key")
            return
        }
        #expect(end.mods == .control)
        #expect(end.text == "e")
    }

    @Test func commandOnOtherKeysIsDropped() {
        var router = TerminalInputRouter()
        router.tapSticky(.command, at: 1)
        guard case .key(let up)? = router.key(usage: TerminalHIDUsage.up).first else {
            Issue.record("⌘↑ sent no key")
            return
        }
        #expect(up.mods.isEmpty)
        #expect(router.insertText("x") == [.text("x")])
    }

    @Test func shiftTabIsBackTabAndShiftUppercasesOneLetter() {
        var router = TerminalInputRouter()
        router.tapSticky(.shift, at: 1)
        guard case .key(let tab)? = router.key(usage: TerminalHIDUsage.tab).first else {
            Issue.record("⇧Tab sent no key")
            return
        }
        #expect(tab.mods == .shift)
        router.tapSticky(.shift, at: 2)
        #expect(router.insertText("q") == [.text("Q")])
        // Armed: one key, then off.
        #expect(router.insertText("q") == [.text("q")])
    }

    /// Review finding: Send's Return after its paste is a bare Enter. An armed
    /// ⇧ (or a locked ⌃) left from the key row made it Shift-Enter, which
    /// Claude Code and Codex read as a new line, so the prompt never ran.
    @Test func theComposersReturnIgnoresStickyModifiers() {
        var router = TerminalInputRouter()
        router.tapSticky(.shift, at: 1)
        router.tapSticky(.control, at: 2)
        router.tapSticky(.control, at: 2.1)
        guard case .key(let enter)? = router.plainKey(usage: TerminalHIDUsage.enter).first else {
            Issue.record("no Return")
            return
        }
        #expect(enter.mods.isEmpty)
        // And the modifiers are still there for the next key.
        #expect(router.sticky.shift != .off)
        #expect(router.sticky.control == .locked)
    }

    @Test func everyModifierLocksOnADoubleTap() {
        for modifier in TerminalStickyModifiers.Modifier.allCases {
            var sticky = TerminalStickyModifiers()
            sticky.tap(modifier, at: 5)
            sticky.tap(modifier, at: 5.3)
            #expect(sticky.state(modifier) == .locked)
            #expect(sticky.consume().contains(modifier.keyMod))
            #expect(sticky.state(modifier) == .locked)
            sticky.reset()
            #expect(sticky.state(modifier) == .off)
        }
    }
}

/// The key row: classic cmux iOS's keys in its default order.
@Suite struct TerminalKeyRowTests {
    @Test func theRowIsClassicsOrder() {
        #expect(Array(KeyBarKey.row.prefix(10)) == [
            .control, .alternate, .command, .shift, .paste, .tab, .escape, .returnKey, .chord("c"), .chord("d"),
        ])
        #expect(Array(KeyBarKey.row.suffix(3)) == [.zoomOut, .zoomIn, .hideChrome])
        #expect(Set(KeyBarKey.row).count == KeyBarKey.row.count)
        // The compose key is pinned, never in the scroller.
        #expect(!KeyBarKey.row.contains(.composer))
        #expect(KeyBarKey.chord("l").label == "Clear")
        #expect(KeyBarKey.control.label == "⌃")
    }

    @Test func launchersTypeClassicsCommands() {
        #expect(KeyBarLauncher.claude.command == "claude --dangerously-skip-permissions")
        #expect(KeyBarLauncher.claude.pressesReturn)
        #expect(KeyBarLauncher.codex.pressesReturn)
        // Ollama waits for the model name.
        #expect(KeyBarLauncher.ollama.command == "ollama run ")
        #expect(!KeyBarLauncher.ollama.pressesReturn)
    }

    @Test func zoomStepsOnePointWithinTheSettingsRange() {
        let zoom = TerminalFontZoom(sizes: 9...24)
        #expect(zoom.step(12, larger: true) == 13)
        #expect(zoom.step(12, larger: false) == 11)
        #expect(zoom.step(24, larger: true) == 24)
        #expect(zoom.step(9, larger: false) == 9)
    }
}

/// Classic cmux iOS's compose key (`ComposerDockState`): a tap never closes
/// a composer the person is trying to reach.
@Suite struct ComposerDockStateTests {
    @Test func closedOpens() {
        let dock = ComposerDockState(chromeHidden: false, composerPresented: false, fieldFocused: false)
        #expect(dock.intentForComposeKeyTap() == .openComposer)
    }

    @Test func shownButUnfocusedOrHiddenRevealsAndFocuses() {
        #expect(ComposerDockState(chromeHidden: false, composerPresented: true, fieldFocused: false)
            .intentForComposeKeyTap() == .revealAndFocusComposer)
        #expect(ComposerDockState(chromeHidden: true, composerPresented: true, fieldFocused: true)
            .intentForComposeKeyTap() == .revealAndFocusComposer)
    }

    @Test func onlyShownAndFocusedCloses() {
        let dock = ComposerDockState(chromeHidden: false, composerPresented: true, fieldFocused: true)
        #expect(dock.intentForComposeKeyTap() == .closeComposer)
    }
}

/// The dock: key row always, composer open by default, Hide Toolbar folds both.
@Suite struct TerminalDockVisibilityTests {
    @Test func keyboardVisibilityIsLocalToTheIPadDetail() {
        let detail = CGRect(x: 320, y: 96, width: 500, height: 720)
        let floating = CGRect(x: 10, y: 240, width: 290, height: 230)
        #expect(TerminalDockVisibility.overlap(keyboard: floating, viewport: detail) == 0)
        #expect(TerminalDockVisibility.overlap(keyboard: floating.offsetBy(dx: 400, dy: 0), viewport: detail) == 230)
        let docked = CGRect(x: 0, y: 600, width: 820, height: 300)
        #expect(TerminalDockVisibility.overlap(keyboard: docked, viewport: detail) == 216)
    }

    @Test func theKeyRowShowsWithTheKeyboardUpOrDown() {
        var dock = TerminalDockVisibility()
        #expect(dock.showsKeyRow && dock.showsComposer)
        dock.keyboardWillShow(visibleHeight: 336)
        #expect(dock.softKeyboard == .shown)
        #expect(dock.showsKeyRow)
        dock.keyboardWillHide()
        dock.keyboardDidHide()
        #expect(dock.showsKeyRow)
        // A hardware keyboard's bar is no soft keyboard.
        dock.keyboardWillShow(visibleHeight: 44)
        #expect(dock.softKeyboard == .none)
    }

    @Test func hideToolbarFoldsBothAndKeepsTheComposerOpen() {
        var dock = TerminalDockVisibility()
        dock.chromeHidden = true
        #expect(!dock.showsKeyRow && !dock.showsComposer)
        #expect(dock.composerPresented)
        dock.chromeHidden = false
        #expect(dock.showsComposer)
    }

    @Test func restingHeightFollowsWhatShows() {
        let metrics = TerminalDockMetrics()
        let line: CGFloat = 20.29
        // SF body: 20.29 + 2 x (3 + 6) = 38.3 -> the 40 pt circles win.
        #expect(metrics.restingComposerHeight(lineHeight: line) == 40)
        #expect(metrics.restingStackHeight(lineHeight: line, visibility: TerminalDockVisibility()) == CGFloat(28 + 8 + 40))
        #expect(metrics.restingStackHeight(lineHeight: line, visibility: TerminalDockVisibility(composerPresented: false)) == 28)
        #expect(metrics.restingStackHeight(lineHeight: line, visibility: TerminalDockVisibility(chromeHidden: true)) == 0)
        // Larger text: taller, but still fixed for that size.
        #expect(metrics.restingComposerHeight(lineHeight: 40) == 58)
    }
}

@Suite struct JoystickAndComposerGeometryTests {
    @Test func theThumbsCenterReachesTheCirclesEdgeAndNoFarther() {
        let geometry = JoystickGeometry()
        #expect(JoystickGeometry.circle == 28)
        // The dot's center stops on the circle's edge (14 pt), not 48 pt out.
        #expect(JoystickGeometry.travel == 14)
        #expect(geometry.thumbOffset(for: CGSize(width: 4, height: -3)) == CGSize(width: 4, height: -3))
        // The screenshot's case: a long drag up moves the dot 14 pt.
        // (Scaling rounds: 200 x 14 / 200 is 14.000000000000002.)
        let up = geometry.thumbOffset(for: CGSize(width: 0, height: -120))
        #expect(abs(up.width) < 0.001 && abs(up.height + 14) < 0.001)
        let right = geometry.thumbOffset(for: CGSize(width: 200, height: 0))
        #expect(abs(right.width - 14) < 0.001 && abs(right.height) < 0.001)
        // Diagonally it keeps the finger's direction, on the same edge.
        let diagonal = geometry.thumbOffset(for: CGSize(width: 60, height: 80))
        #expect(abs(hypot(diagonal.width, diagonal.height) - 14) < 0.001)
        #expect(abs(diagonal.width / diagonal.height - 0.75) < 0.001)
        let corner = geometry.thumbOffset(for: CGSize(width: -500, height: 500))
        #expect(abs(hypot(corner.width, corner.height) - JoystickGeometry.circle / 2) < 0.001)
    }
}

/// Codex QA F5: the joystick repeats like a held key.
@Suite struct JoystickRepeatTests {
    let rule = JoystickRepeat()

    @Test func aFlickSendsExactlyOneArrow() {
        #expect(rule.arrows(holding: 0.15, at: 40) == 1)
        #expect(rule.arrows(holding: 0.39, at: 48) == 1)
        #expect(rule.arrows(holding: 0.3, at: 4) == 0)
    }

    @Test func aHoldRepeatsAfter400msAtAboutTenASecond() {
        #expect(rule.rate(distance: 20) == 10)
        // 1.2 s at 30 pt: 1 + 0.8 s x 11.5 = 10 arrows, not ~40.
        #expect(rule.arrows(holding: 1.2, at: 30) <= 10)
        #expect(rule.interval(distance: 20) == .milliseconds(100))
    }

    @Test func theRateRisesGentlyWithDistanceAndIsCapped() {
        #expect(rule.rate(distance: 36) > rule.rate(distance: 24))
        #expect(rule.rate(distance: 48) == JoystickRepeat.fastestRate)
        #expect(rule.rate(distance: 200) == JoystickRepeat.fastestRate)
        #expect(JoystickRepeat.fastestRate <= 20)
    }
}

/// The key row's leading fade, ported from classic's `AccessoryEdgeFadeTests`.
@Suite struct KeyRowFadeTests {
    @Test func opaqueAtRestAndInTheRubberBand() {
        #expect(KeyRowFade().leadingEdgeAlpha(scrolled: 0) == 1)
        #expect(KeyRowFade().leadingEdgeAlpha(scrolled: -4) == 1)
        #expect(KeyRowFade().leadingEdgeAlpha(scrolled: -30) == 1)
    }

    @Test func rampsWithTheFirstPointsOfScroll() {
        #expect(abs(KeyRowFade().leadingEdgeAlpha(scrolled: 6) - 0.75) < 0.0001)
        #expect(abs(KeyRowFade().leadingEdgeAlpha(scrolled: 8) - 2.0 / 3.0) < 0.0001)
        #expect(abs(KeyRowFade().leadingEdgeAlpha(scrolled: 12) - 0.5) < 0.0001)
    }

    @Test func fullOnceScrolledABand() {
        #expect(KeyRowFade().leadingEdgeAlpha(scrolled: 24) == 0)
        #expect(KeyRowFade().leadingEdgeAlpha(scrolled: 500) == 0)
    }

    @Test func bandNeverWiderThanTheScroller() {
        #expect(KeyRowFade().bandWidth(viewportWidth: 240) == 24)
        #expect(KeyRowFade().bandWidth(viewportWidth: 10) == 10)
        #expect(KeyRowFade().bandWidth(viewportWidth: 0) == 0)
    }

    /// The offset the fade follows (shared by the terminal's row and the browser's key bar):
    /// the raw offset on a half-point grid, nothing at rest behind the leading inset (the
    /// terminal's -4, the browser's -20 or -34 side inset), never past the band.
    @Test func tracksTheRawOffsetUpToTheBand() {
        let fade = KeyRowFade()
        #expect(fade.tracked(distance: -4) == 0)
        #expect(fade.tracked(distance: -34) == 0)
        #expect(fade.tracked(distance: 0.2) == 0)
        #expect(fade.tracked(distance: 8.3) == 8.5)
        #expect(fade.tracked(distance: 23.9) == 24)
        #expect(fade.tracked(distance: 700) == KeyRowFade.width)
    }

    /// Aziz, 2026-12-04, on the browser's key bar: "make sure the scroll edge effect is
    /// implemented exactly as you have done with the terminal composer bar scroll edge
    /// effect." Both rows read one fade: at the browser row's rest (the side inset as the
    /// leading content margin) there is none, at 8 pt a third, past the band all of it.
    @Test func browserRowFadesAsTheTerminalRowDoes() {
        let fade = KeyRowFade()
        for rest in [-4.0, -20.0, -34.0] {
            #expect(fade.leadingEdgeAlpha(scrolled: fade.tracked(distance: rest)) == 1)
        }
        #expect(abs(fade.leadingEdgeAlpha(scrolled: fade.tracked(distance: 8)) - 2.0 / 3.0) < 0.0001)
        #expect(fade.leadingEdgeAlpha(scrolled: fade.tracked(distance: 28)) == 0)
        // Both rows leave the same lift room above and below their keys.
        #expect(KeyRowMetrics.liftRoom == 8)
    }

    /// The browser row's trailing edge, at its pinned Hide Keyboard: the same fade mirrored,
    /// by how far the last key lies past the edge. The row on an iPhone 17 Pro: 480 pt of
    /// keys, a 34 pt leading and 8 pt trailing inset, a 322 pt scroller (402 less Hide
    /// Keyboard's 80), so it scrolls from -34 to 166.
    /// The browser row on an iPhone 17 Pro: 438 pt of keys with a 34 pt side inset and an 8 pt
    /// gap before Hide Keyboard (`ScrollGeometry` counts both in its content width, 480), in a
    /// 322 pt scroller. Its end is at offset 124 (438 + 8 - 322).
    @Test func trailingFadeFollowsTheKeysLeftPastTheEdge() {
        let fade = KeyRowFade()
        func alpha(at offset: CGFloat) -> Double {
            fade.leadingEdgeAlpha(scrolled: fade.tracked(distance: fade.trailingDistance(
                contentWidth: 480, containerWidth: 322, offset: offset, margins: 42)))
        }
        // At rest and in the middle more keys lie past Hide Keyboard: the full fade.
        #expect(alpha(at: -34) == 0)
        #expect(alpha(at: 60) == 0)
        #expect(alpha(at: 92) == 0)
        // It eases out over the last key's final 24 pt (8 pt left past the edge: two thirds of
        // the key shows there), and is gone once the key is whole, at the end and in the rubber band.
        #expect(abs(alpha(at: 108) - 2.0 / 3.0) < 0.0001)
        #expect(alpha(at: 116) == 1)
        #expect(alpha(at: 124) == 1)
        #expect(alpha(at: 140) == 1)
    }

    /// The bug the iPhone 17 Pro capture showed: with the margins left in, the row's end still
    /// counted 34 pt of keys past the edge, so the last key dimmed into Hide Keyboard.
    @Test func theRowsEndHasNoTrailingFadeWhateverItsSideInset() {
        let fade = KeyRowFade()
        for side in [CGFloat(4), 16, 20, 34] {
            let keys: CGFloat = 438, gap: CGFloat = 8, container: CGFloat = 322
            let end = keys + gap - container
            let distance = fade.trailingDistance(contentWidth: keys + side + gap, containerWidth: container,
                                                 offset: end, margins: side + gap)
            #expect(fade.leadingEdgeAlpha(scrolled: fade.tracked(distance: distance)) == 1, "side \(side)")
        }
    }
}

#if DEBUG
/// `-cmux-mobile-keybar-offset POINTS` (or `end`) starts either key row scrolled, for UI tests.
@Suite struct KeyRowDebugOffsetTests {
    @Test func readsPointsOrTheEnd() {
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset", "28"]) == .offset(28))
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset", "end"]) == .end)
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset"]) == nil)
        #expect(KeyRowDebug.parse(["app"]) == nil)
    }

    /// TerminalKeyRowEdgesUITests starts the row with keys past either edge by the same amount
    /// (`past-12`, `end-12`: mirror images), and reads a fade against the row with neither edge drawn.
    @Test func readsADistancePastEitherEdgeAndHiddenEdges() {
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset", "past-12"]) == .pastLeading(12))
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset", "end-10.5"]) == .pastTrailing(10.5))
        #expect(KeyRowDebug.parse(["app", "-cmux-mobile-keybar-offset", "end-x"]) == nil)
        #expect(KeyRowDebug.hidesEdges(["app", "-cmux-mobile-keybar-edges", "hidden"]))
        #expect(!KeyRowDebug.hidesEdges(["app", "-cmux-mobile-keybar-edges", "shown"]))
        #expect(!KeyRowDebug.hidesEdges(["app"]))
    }
}
#endif
