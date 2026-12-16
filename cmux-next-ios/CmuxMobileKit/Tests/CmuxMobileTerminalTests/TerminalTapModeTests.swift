#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Tap Mode: a terminal tab where the keyboard never comes up. Taps scroll, select, open links and
/// click a full-screen app; only the keyboard and compose keys (which end the mode) raise it.
@MainActor
@Suite struct TerminalTapModeTests {
    @MainActor
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    func model() -> TerminalModel {
        TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "zsh")
    }

    @Test func turningItOnBringsBackAHiddenToolbarAndAnnouncesIt() {
        let model = model()
        model.setChromeHidden(true)
        model.setTapMode(true)
        #expect(model.tapMode)
        #expect(!model.chromeHidden, "the mode's key must show")
        #expect(model.tapModeAnnouncements == 1)
        #expect(model.tapModeMenuTitle == "Turn Off Tap Mode")
        model.setTapMode(true)
        #expect(model.tapModeAnnouncements == 1, "turning on twice announced twice")
        model.toggleTapMode()
        #expect(!model.tapMode)
        #expect(model.tapModeMenuTitle == "Turn On Tap Mode")
    }

    @Test func nothingButTheKeysFocusesTheComposer() {
        let model = model()
        model.setTapMode(true)
        let before = model.composerFocusRequest
        model.focusComposer()
        #expect(model.composerFocusRequest == before, "the composer took focus in Tap Mode")
    }

    @Test func theKeyboardKeyEndsTheModeAndAsksForTheKeyboard() {
        let model = model()
        model.setTapMode(true)
        let before = model.composerFocusRequest
        model.toggleKeyboard()
        #expect(!model.tapMode)
        #expect(model.composerFocusRequest == before + 1, "the keyboard key raised nothing")
    }

    /// Tap Mode Entry `hideKey`: the keyboard key that puts the keyboard away turns the mode on;
    /// in the other variants it only hides the keyboard.
    @Test(.serialized, arguments: [("hideKey", true), ("handKey", false), ("longPress", false)])
    func hidingTheKeyboardEntersTheModeOnlyInItsVariant(entry: String, enters: Bool) {
        let defaults = UserDefaults.standard
        let key = "devswitch.terminal.tapModeEntry"
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        defaults.set(entry, forKey: key)
        let model = model()
        model.keyboardVisible = true
        model.toggleKeyboard()
        #expect(model.tapMode == enters, "\(entry)")
    }

    @Test func theComposeKeyEndsTheModeAndOpensTheField() {
        let model = model()
        model.composerPresented = false
        model.setTapMode(true)
        model.composeKeyTapped()
        #expect(!model.tapMode)
        #expect(model.composerPresented)
        #expect(model.composerFocusOnAppear)
    }

    @Test func theDockKeepsTheComposerInItsSlotDimmed() {
        var dock = TerminalDockVisibility(tapMode: true)
        #expect(dock.showsKeyRow)
        #expect(dock.showsComposer, "Tap Mode folded the composer: the key row slid on every toggle")
        #expect(dock.dimsComposer)
        dock.composerPresented = false
        #expect(!dock.dimsComposer)
        dock.composerPresented = true
        dock.tapMode = false
        #expect(dock.showsComposer && !dock.dimsComposer)
    }
}

#if DEBUG
/// The page itself: a tap on the rows in Tap Mode leaves the keyboard down, where it otherwise
/// raises it, and the keyboard key brings it back.
@MainActor
@Suite(.serialized) struct TerminalTapModePageTests {
    @Test func aTapOnTheRowsRaisesNoKeyboard() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        let screen = page.screen
        screen.model.setTapMode(true)
        screen.debugTapTerminal()
        try await Task.sleep(for: .milliseconds(300)) // test: a first responder change would land by now
        #expect(!screen.surface.isFirstResponder, "a tap raised the keyboard in Tap Mode")

        // The control: the same tap out of Tap Mode takes the keyboard.
        screen.model.setTapMode(false)
        screen.debugTapTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { screen.surface.isFirstResponder }
        #expect(screen.surface.isFirstResponder, "the tap never raised the keyboard outside Tap Mode")
    }

    /// Tap Mode Entry `twoFingers`: the page has a two-finger tap on its rows, and it turns the
    /// mode on and off only in that variant. (XCUITest's `twoFingerTap` finds no point on the
    /// iOS 27 simulator, so the UI walk cannot make one.)
    @Test func aTwoFingerTapTogglesTheModeOnlyInItsVariant() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        let screen = page.screen
        let twoFinger = screen.view.gestureRecognizers?.compactMap { $0 as? UITapGestureRecognizer }
            .first { $0.numberOfTouchesRequired == 2 }
        #expect(twoFinger != nil, "no two-finger tap on the page")
        let defaults = UserDefaults.standard
        let key = "devswitch.terminal.tapModeEntry"
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        defaults.set("twoFingers", forKey: key)
        screen.debugTwoFingerTap()
        #expect(screen.model.tapMode)
        screen.debugTwoFingerTap()
        #expect(!screen.model.tapMode)
        defaults.set("handKey", forKey: key)
        screen.debugTwoFingerTap()
        #expect(!screen.model.tapMode, "a two-finger tap turned the mode on outside its variant")
    }

    /// Turning Tap Mode on or off moves nothing in the dock: the composer keeps its slot and
    /// only dims (Aziz, 2026-12-15: the off transition was still "bad" with the composer folding
    /// away and back, which slid the key row under the finger on the hand key).
    @Test func togglingMovesNothingAndDimsTheComposer() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        let screen = page.screen
        let before = screen.debugDockFrames
        screen.model.setTapMode(true)
        try await TerminalPredictionInputTests.waitUntil(2) { screen.debugComposerDrawn.alpha < 0.5 }
        #expect(!screen.debugComposerDrawn.hidden, "the composer left its slot in Tap Mode")
        #expect(screen.debugComposerDrawn.alpha < 0.5, "the composer was not dimmed")
        #expect(screen.debugDockFrames == before, "turning Tap Mode on moved the dock")
        screen.model.setTapMode(false)
        try await TerminalPredictionInputTests.waitUntil(2) { screen.debugComposerDrawn.alpha == 1 }
        #expect(screen.debugComposerDrawn.alpha == 1, "the composer stayed dimmed")
        #expect(screen.debugDockFrames == before, "turning Tap Mode off moved the dock")
    }

    /// A tap on the dimmed composer ends Tap Mode and focuses the field.
    @Test func aTapOnTheDimmedComposerEndsTheModeAndFocusesIt() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        let screen = page.screen
        screen.model.setTapMode(true)
        let requests = screen.model.composerFocusRequest
        screen.debugTapComposerShield()
        #expect(!screen.model.tapMode)
        #expect(screen.model.composerPresented)
        #expect(screen.model.composerFocusRequest == requests + 1, "the field was not asked to take focus")
    }

    @Test func turningItOnPutsTheKeyboardDown() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        let screen = page.screen
        screen.focusTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { screen.surface.isFirstResponder }
        try #require(screen.surface.isFirstResponder, "the terminal never took the keyboard")
        screen.model.setTapMode(true)
        #expect(!screen.surface.isFirstResponder, "the keyboard stayed up in Tap Mode")
        screen.model.toggleKeyboard()
        try await TerminalPredictionInputTests.waitUntil(2) { screen.surface.isFirstResponder }
        #expect(!screen.model.tapMode)
        #expect(screen.surface.isFirstResponder, "the keyboard key did not bring the keyboard back")
    }
}
#endif
#endif
