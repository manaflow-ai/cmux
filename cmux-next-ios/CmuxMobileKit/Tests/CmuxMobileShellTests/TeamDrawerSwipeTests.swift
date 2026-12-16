#if os(iOS)
@testable import CmuxMobileDesign
import Testing
import UIKit
@testable import CmuxMobileShell

/// Aziz, 2026-12-07: "swiping teams sidebar doesnt work when chief tab is focused". The drawer's swipe
/// now opens Teams over Chief's conversation too, sharing it with the conversation's own rightward drags
/// (the reply swipe on a message): from the left edge strip the drawer goes first, anywhere else the
/// content does, and a drag that starts on text being edited is the text's.
@MainActor
@Suite(.serialized) struct TeamDrawerSwipeTests {
    /// Content that takes rightward drags with `own` (as Chief's root takes its reply swipe).
    final class SharingController: UIViewController, TeamDrawerSwipeSharing {
        let own = UIPanGestureRecognizer()
        let other = UIPanGestureRecognizer()
        let field = UITextField(frame: CGRect(x: 20, y: 780, width: 300, height: 36))
        let readOnly = UITextView(frame: CGRect(x: 20, y: 200, width: 300, height: 80))

        override func viewDidLoad() {
            super.viewDidLoad()
            let row = UIView(frame: CGRect(x: 0, y: 300, width: 402, height: 60))
            row.addGestureRecognizer(own)
            row.addGestureRecognizer(other)
            view.addSubview(row)
            readOnly.isEditable = false
            view.addSubview(readOnly)
            view.addSubview(field)
        }

        func takesRightwardDrags(_ recognizer: UIGestureRecognizer) -> Bool { recognizer === own }
    }

    func container(content: UIViewController) -> (SidebarContainerViewController, UIWindow) {
        let controller = SidebarContainerViewController(model: SidebarModel(), sidebar: UIViewController(), content: content)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (controller, window)
    }

    func drawerPan(_ drawer: SidebarContainerViewController) throws -> UIGestureRecognizer {
        try #require(drawer.view.gestureRecognizers?.first { $0 is UIPanGestureRecognizer })
    }

    /// The strip is UIKit's own edge pan's (``EdgeBackSwipe/stripWidth``), along the left edge.
    @Test func theDrawerGoesFirstOnlyFromTheEdgeStrip() {
        #expect(TeamDrawerSwipe.first(touchDownX: 0, width: 402) == .drawer)
        #expect(TeamDrawerSwipe.first(touchDownX: EdgeBackSwipe.stripWidth, width: 402) == .drawer)
        #expect(TeamDrawerSwipe.first(touchDownX: EdgeBackSwipe.stripWidth + 1, width: 402) == .content)
        #expect(TeamDrawerSwipe.first(touchDownX: 200, width: 402) == .content)
        #expect(TeamDrawerSwipe.first(touchDownX: 395, width: 402, rightToLeft: true) == .drawer)
    }

    /// Away from the edge the drawer waits for the content's reply swipe to fail (a drag on a message
    /// replies); a recognizer the content does not name is left alone.
    @Test func awayFromTheEdgeTheContentsDragGoesFirst() throws {
        let content = SharingController()
        let (drawer, window) = container(content: content)
        defer { window.isHidden = true }
        let pan = try drawerPan(drawer)
        // No touch seen yet: the content goes first too.
        #expect(drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.own))
        let touch = UITouch()
        withExtendedLifetime(touch) {
            drawer.noteDrawerTouch(touch, at: CGPoint(x: 160, y: 330))
            #expect(drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.own))
            #expect(!drawer.gestureRecognizer(pan, shouldBeRequiredToFailBy: content.own))
            #expect(!drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.other))
            #expect(!drawer.gestureRecognizer(pan, shouldBeRequiredToFailBy: content.other))
        }
    }

    /// The walk up from a recognizer's view asks each responder class once whether it shares the
    /// swipe. It cast every responder on every touch, and each miss can cost a search of every
    /// conformance in the app (part of an 18.0 ms first frame of a fling, 2026-12-12).
    @Test func eachResponderClassIsAskedOnce() throws {
        let content = SharingController()
        let (drawer, window) = container(content: content)
        defer { window.isHidden = true }
        let pan = try drawerPan(drawer)
        #expect(drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.own))
        #expect(!drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.other))
        let asked = SidebarContainerViewController.swipeSharingLookups
        for _ in 0..<5 {
            #expect(drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.own))
            #expect(!drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.other))
        }
        #expect(SidebarContainerViewController.swipeSharingLookups == asked, "a class already asked was asked again")
    }

    /// From the edge strip the content's reply swipe waits for the drawer to fail: an edge swipe over a
    /// message opens Teams.
    @Test func fromTheEdgeTheDrawerGoesFirst() throws {
        let content = SharingController()
        let (drawer, window) = container(content: content)
        defer { window.isHidden = true }
        let pan = try drawerPan(drawer)
        let touch = UITouch()
        withExtendedLifetime(touch) {
            drawer.noteDrawerTouch(touch, at: CGPoint(x: 6, y: 330))
            #expect(!drawer.gestureRecognizer(pan, shouldRequireFailureOf: content.own))
            #expect(drawer.gestureRecognizer(pan, shouldBeRequiredToFailBy: content.own))
            #expect(!drawer.gestureRecognizer(pan, shouldBeRequiredToFailBy: content.other))
        }
    }

    /// Content that shares nothing (every other tab's) is never held back by the drawer.
    @Test func contentThatSharesNothingNeverWaits() throws {
        let plain = UIViewController()
        let (drawer, window) = container(content: plain)
        defer { window.isHidden = true }
        let pan = try drawerPan(drawer)
        let rowPan = UIPanGestureRecognizer()
        plain.view.addGestureRecognizer(rowPan)
        let touch = UITouch()
        withExtendedLifetime(touch) {
            drawer.noteDrawerTouch(touch, at: CGPoint(x: 6, y: 330))
            #expect(!drawer.gestureRecognizer(pan, shouldBeRequiredToFailBy: rowPan))
            #expect(!drawer.gestureRecognizer(pan, shouldRequireFailureOf: rowPan))
        }
    }

    /// A drag that starts on a text field or an editing text view (Chief's message box) never opens the
    /// drawer; a message's read-only text and empty space do.
    @Test func textBeingEditedKeepsItsDrags() {
        RowSwipeActions.shared.closeAll()
        let content = SharingController()
        let (drawer, window) = container(content: content)
        defer { window.isHidden = true }
        #expect(!drawer.mayOpen(at: CGPoint(x: 100, y: 798)), "the message box")
        #expect(drawer.mayOpen(at: CGPoint(x: 100, y: 240)), "a message's read-only text")
        #expect(drawer.mayOpen(at: CGPoint(x: 100, y: 500)), "empty space")
    }

    /// Opening Teams lowers the card's keyboard, by the Teams button (``SidebarModel/open()``) as by a
    /// swipe: it would cover the bottom of the team list.
    @Test func openingTeamsLowersTheCardsKeyboard() throws {
        let content = SharingController()
        let model = SidebarModel()
        let drawer = SidebarContainerViewController(model: model, sidebar: UIViewController(), content: content)
        drawer.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = drawer
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        drawer.view.layoutIfNeeded()
        try #require(content.field.becomeFirstResponder())
        model.open()
        #expect(model.isOpen)
        #expect(!content.field.isFirstResponder, "the keyboard went down with the open")
    }
}
#endif
