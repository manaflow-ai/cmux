#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Keyboard P0, phone build 008ef517 (2026-12-04): with two terminal tabs side by side (one a warm
/// neighbour), the terminal keyboard would not open whatever was tapped. Taking a page out of
/// hit-testing (`isUserInteractionEnabled = false`) resigns a first responder inside it at once, so
/// the only page that may take a keyboard down is the page that holds it, on the update it stops
/// taking input. These pages are plain views with a text view, as a terminal page holds its
/// composer, updated through the same `TerminalTabPage.takeInput` every page update calls.
@MainActor
@Suite(.serialized) struct TerminalPageKeyboardOwnerTests {
    @MainActor
    private final class Rig {
        let window: UIWindow
        let active = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let neighbour = UIView(frame: CGRect(x: 402, y: 0, width: 402, height: 874))
        let field = UITextView(frame: CGRect(x: 16, y: 700, width: 370, height: 40))
        let neighbourField = UITextView(frame: CGRect(x: 16, y: 700, width: 370, height: 40))

        init() {
            let controller = UIViewController()
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.addSubview(active)
            controller.view.addSubview(neighbour)
            active.addSubview(field)
            neighbour.addSubview(neighbourField)
        }

        func close() {
            _ = field.resignFirstResponder()
            _ = neighbourField.resignFirstResponder()
            window.isHidden = true
        }
    }

    /// The active page's composer holds the keyboard; the warm neighbour, never taking input,
    /// updates again and again (every keyboard show re-renders every live page): the keyboard stays.
    @Test func aNeighbourPageNeverTakesTheActivePagesKeyboard() throws {
        let rig = Rig()
        defer { rig.close() }
        TerminalTabPage.takeInput(rig.active, wasInteractive: nil, isInteractive: true)
        TerminalTabPage.takeInput(rig.neighbour, wasInteractive: nil, isInteractive: false)
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")

        for _ in 0 ..< 3 {
            TerminalTabPage.takeInput(rig.neighbour, wasInteractive: false, isInteractive: false)
            TerminalTabPage.takeInput(rig.active, wasInteractive: true, isInteractive: true)
        }
        #expect(rig.field.isFirstResponder, "the neighbour's update left the active page's keyboard up")
        #expect(rig.active.isUserInteractionEnabled)
        #expect(!rig.neighbour.isUserInteractionEnabled, "the neighbour still takes no touches")
        #expect(rig.neighbour.accessibilityElementsHidden)
    }

    /// A page that never took input but whose composer holds the keyboard (the tab New Tab slides
    /// in raises it mid-slide; a takeover's live page adopts the placeholder's focus): its own
    /// non-interactive updates keep the keyboard and the touches it needs to keep it.
    @Test func aPageThatNeverTookInputKeepsTheKeyboardItsComposerRaised() throws {
        let rig = Rig()
        defer { rig.close() }
        TerminalTabPage.takeInput(rig.active, wasInteractive: nil, isInteractive: false)
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")

        TerminalTabPage.takeInput(rig.active, wasInteractive: false, isInteractive: false)
        #expect(rig.field.isFirstResponder, "a page sliding in keeps the keyboard its composer raised")
        #expect(rig.active.isUserInteractionEnabled, "a page holding the keyboard keeps taking touches")

        TerminalTabPage.takeInput(rig.active, wasInteractive: false, isInteractive: true)
        #expect(rig.field.isFirstResponder)
        #expect(rig.active.isUserInteractionEnabled)
    }

    /// The page that holds the keyboard stops taking input (a zoom to the grid, a swipe, the page
    /// menu): its keyboard goes, as in Safari, and the page takes no touches.
    @Test func thePageThatStopsTakingInputLetsItsOwnKeyboardGo() throws {
        let rig = Rig()
        defer { rig.close() }
        TerminalTabPage.takeInput(rig.active, wasInteractive: nil, isInteractive: true)
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")

        TerminalTabPage.takeInput(rig.active, wasInteractive: true, isInteractive: false)
        #expect(!rig.field.isFirstResponder)
        #expect(!rig.active.isUserInteractionEnabled)
        #expect(rig.active.accessibilityElementsHidden)

        TerminalTabPage.takeInput(rig.active, wasInteractive: false, isInteractive: true)
        #expect(rig.active.isUserInteractionEnabled, "back in, the page takes touches again")
        #expect(!rig.active.accessibilityElementsHidden)
    }

    /// A page that stops taking input while another page holds the keyboard (the page swiped away
    /// from while the arriving tab's composer is focused) leaves that keyboard alone.
    @Test func aPageThatStopsTakingInputLeavesAnotherPagesKeyboard() throws {
        let rig = Rig()
        defer { rig.close() }
        TerminalTabPage.takeInput(rig.active, wasInteractive: nil, isInteractive: true)
        TerminalTabPage.takeInput(rig.neighbour, wasInteractive: nil, isInteractive: true)
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")

        TerminalTabPage.takeInput(rig.neighbour, wasInteractive: true, isInteractive: false)
        #expect(rig.field.isFirstResponder, "only the page holding the keyboard ends its editing")
        #expect(!rig.neighbour.isUserInteractionEnabled)
    }

    /// A takeover's held page (the placeholder's, drawn over the live page until it draws) stops
    /// taking input while its composer holds the keyboard: it hands the keyboard over instead of
    /// ending it, and keeps its touches until the new composer has taken it.
    @Test func aHeldPageHandsItsKeyboardOverInsteadOfEndingIt() throws {
        let rig = Rig()
        defer { rig.close() }
        TerminalTabPage.takeInput(rig.active, wasInteractive: nil, isInteractive: true)
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")

        TerminalTabPage.takeInput(rig.active, wasInteractive: true, isInteractive: false, handsKeyboardOver: true)
        #expect(rig.field.isFirstResponder, "the held page's keyboard stays for the new composer")
        #expect(rig.active.isUserInteractionEnabled)

        try #require(rig.neighbourField.becomeFirstResponder(), "the new composer takes the keyboard")
        TerminalTabPage.takeInput(rig.active, wasInteractive: false, isInteractive: false, handsKeyboardOver: true)
        #expect(!rig.active.isUserInteractionEnabled, "handed over, the held page takes no touches")
        #expect(rig.neighbourField.isFirstResponder)
    }

    /// The grid opens: a card's page is taken out of hit-testing, and a keyboard it held goes first.
    @Test func aCardPageLetsItsKeyboardGoBeforeLeavingHitTesting() throws {
        let rig = Rig()
        defer { rig.close() }
        try #require(rig.field.becomeFirstResponder(), "the test host can focus the field")
        TerminalTabHost.releaseKeyboard(rig.neighbour)
        #expect(rig.field.isFirstResponder, "a page without the keyboard ends no editing")
        TerminalTabHost.releaseKeyboard(rig.active)
        TerminalTabHost.expose(rig.active, false)
        #expect(!rig.field.isFirstResponder)
        #expect(!rig.active.isUserInteractionEnabled)
    }
}
#endif
