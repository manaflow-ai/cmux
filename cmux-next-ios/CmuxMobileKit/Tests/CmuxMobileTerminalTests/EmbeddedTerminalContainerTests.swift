#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// One tab has one terminal controller; every page built for it is a container that holds it.
/// A second page built off screen (a navigation page restored at launch under the one shown)
/// took it in its `viewDidLoad` and kept it there: the page on screen drew a black page, or a
/// controller laid out for the other page, until the tab was opened again (Aziz, 2026-11-28:
/// "terminal view overlays everything"; on the simulator the page on screen held an empty
/// container while the controller sat in the hidden navigation page).
@MainActor
@Suite struct EmbeddedTerminalContainerTests {
    private func makeTerminal() -> TerminalViewController {
        let model = TerminalModel(session: MockTerminalSession(playsIntro: false), artifactSource: MockArtifactSource(),
                                  title: "zsh")
        return TerminalViewController(model: model, chrome: .embedded)
    }

    private func show(_ container: UIViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        window.rootViewController = container
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return window
    }

    @Test func aPageLoadedOffScreenLeavesTheTerminalOnTheShownPage() {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        let window = show(shown)
        #expect(terminal.parent === shown)

        // Built off screen: loads its view, never appears.
        let hidden = EmbeddedTerminalContainer(terminal: terminal)
        hidden.loadViewIfNeeded()
        #expect(terminal.parent === shown)
        #expect(terminal.view.superview === shown.view)
        window.isHidden = true
    }

    @Test func theShownPageTakesTheTerminalBackFromOneGoneFromTheWindow() {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        let window = show(shown)

        // Another page appears with it (the newest on screen takes it, as before) ...
        let other = EmbeddedTerminalContainer(terminal: terminal)
        let otherWindow = show(other)
        #expect(terminal.parent === other)

        // ... then leaves the window: the page still shown takes it back on its next update.
        otherWindow.isHidden = true
        otherWindow.rootViewController = nil
        shown.adoptIfStranded()
        #expect(terminal.parent === shown)
        #expect(terminal.view.superview === shown.view)
        #expect(terminal.view.frame == shown.view.bounds)
        window.isHidden = true
    }

    /// The page that took it leaves the window: the page still shown has it again at once,
    /// with no update of its own (on the simulator nothing updated the page shown, which stayed
    /// black).
    @Test func aPageLeavingTheWindowHandsTheTerminalBack() {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        let window = show(shown)
        let other = EmbeddedTerminalContainer(terminal: terminal)
        let otherWindow = show(other)
        #expect(terminal.parent === other)
        otherWindow.rootViewController = nil
        otherWindow.isHidden = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(terminal.parent === shown)
        #expect(terminal.view.superview === shown.view)
        window.isHidden = true
    }

    /// Each page lays the shared controller out for itself: the page that gets it back puts
    /// its own insets on it, not the ones the page that left set last.
    @Test func thePageThatTakesItBackAppliesItsOwnInsets() {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        shown.pageInsets = UIEdgeInsets(top: 120, left: 0, bottom: 34, right: 0)
        let window = show(shown)
        #expect(terminal.embeddedInsets == shown.pageInsets)
        let other = EmbeddedTerminalContainer(terminal: terminal)
        other.pageInsets = UIEdgeInsets(top: 62, left: 0, bottom: 98, right: 0)
        let otherWindow = show(other)
        #expect(terminal.embeddedInsets == other.pageInsets)
        otherWindow.rootViewController = nil
        otherWindow.isHidden = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(terminal.parent === shown)
        #expect(terminal.embeddedInsets == shown.pageInsets)
        window.isHidden = true
    }

    /// A page that took it and was dropped without ever reaching a window (SwiftUI builds and
    /// drops pages at launch) hands it back as it goes.
    @Test func aDroppedPageHandsItBack() async throws {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        let window = show(shown)
        do {
            let dropped = EmbeddedTerminalContainer(terminal: terminal)
            // Took it while the page shown was briefly out of the window (a launch reflow).
            window.isHidden = true
            let holder = UIWindow(frame: window.frame)
            holder.rootViewController = dropped
            holder.makeKeyAndVisible()
            #expect(terminal.parent === dropped)
            holder.rootViewController = nil
            holder.isHidden = true
            window.isHidden = false
        }
        try await Task.sleep(for: .milliseconds(200)) // test: the dropped page's hand-back task runs
        #expect(terminal.parent === shown)
        #expect(terminal.view.superview === shown.view)
        window.isHidden = true
    }

    @Test func aPageOffScreenNeverTakesItBack() {
        let terminal = makeTerminal()
        let shown = EmbeddedTerminalContainer(terminal: terminal)
        let window = show(shown)
        let hidden = EmbeddedTerminalContainer(terminal: terminal)
        hidden.loadViewIfNeeded()
        hidden.adoptIfStranded()
        #expect(terminal.parent === shown)
        window.isHidden = true
    }
}
#endif
