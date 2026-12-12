#if os(iOS)
import CmuxMobileDesign
import Testing
import UIKit
@testable import CmuxMobileShell

/// On iPhone Duo's inner display (regular width and height) the team drawer
/// slides in over the card instead of pushing it. The card holds the
/// Workspaces split view, whose columns follow the fold; a pushed card moved
/// the fold in the split's coordinates and a fold change while the drawer
/// was open squeezed the list to about 115 pt. The phone layout keeps the
/// push, and a fold or unfold with the drawer open switches in place.
@MainActor
@Suite(.serialized) struct DrawerWideLayoutTests {
    @MainActor
    struct Drawer {
        let controller: SidebarContainerViewController
        let model: SidebarModel
        let sidebar: UIViewController
        let content: UIViewController
        let window: UIWindow
        var card: UIView { content.view.superview! }
        var sidebarIsInFront: Bool {
            let views = controller.view.subviews
            return views.firstIndex(of: sidebar.view)! > views.firstIndex(of: card)!
        }

        func layout(_ layout: CmuxMobileLayoutClass) {
            let size: UIUserInterfaceSizeClass = layout == .wide ? .regular : .compact
            controller.traitOverrides.horizontalSizeClass = size
            controller.traitOverrides.verticalSizeClass = .regular
            controller.updateTraitsIfNeeded()
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }

        func resize(width: CGFloat) {
            var frame = controller.view.frame
            frame.size.width = width
            controller.view.frame = frame
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }
    }

    func drawer(_ layout: CmuxMobileLayoutClass) -> Drawer {
        let model = SidebarModel()
        let sidebar = UIViewController()
        let content = UIViewController()
        let controller = SidebarContainerViewController(model: model, sidebar: sidebar, content: content)
        controller.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let drawer = Drawer(controller: controller, model: model, sidebar: sidebar, content: content, window: window)
        drawer.layout(layout)
        return drawer
    }

    @Test func theWideDrawerSlidesOverAStillCard() {
        let drawer = drawer(.wide)
        defer { drawer.window.isHidden = true }
        #expect(drawer.controller.overlays)
        #expect(drawer.sidebarIsInFront)
        drawer.model.open()
        #expect(drawer.model.isOpen)
        #expect(drawer.card.transform == .identity, "the card, and the fold in its split view, stay put")
        #expect(drawer.sidebar.view.transform.tx == 0)
        #expect(drawer.card.layer.cornerRadius == 0, "a card that does not move keeps square corners")
        #expect(!drawer.sidebar.view.isHidden)
        #expect(drawer.content.view.accessibilityElementsHidden)
        drawer.model.close()
        #expect(drawer.card.transform == .identity)
        #expect(drawer.sidebar.view.isHidden)
        #expect(!drawer.content.view.accessibilityElementsHidden)
    }

    @Test func theWideDrawerFollowsTheFingerWithoutAGapPastItsWidth() {
        let drawer = drawer(.wide)
        defer { drawer.window.isHidden = true }
        let width = drawer.sidebar.view.bounds.width
        drawer.model.beginTracking()
        drawer.model.track(translationX: 120)
        #expect(drawer.sidebar.view.transform.tx == 120 - width)
        #expect(drawer.card.transform == .identity)
        drawer.model.track(translationX: width + 200)
        #expect(drawer.sidebar.view.transform.tx == 0, "no rubber band: the leading edge stays covered")
        drawer.model.endTracking(velocityX: 0)
        #expect(drawer.model.isOpen)
    }

    @Test func aFoldOrUnfoldWithTheDrawerOpenSwitchesInPlace() {
        let drawer = drawer(.wide)
        defer { drawer.window.isHidden = true }
        drawer.model.open()
        // Folded shut: the cover display is the phone layout, which pushes.
        drawer.layout(.phone)
        #expect(!drawer.controller.overlays)
        #expect(drawer.model.isOpen)
        #expect(!drawer.sidebarIsInFront)
        #expect(drawer.card.transform.tx == drawer.sidebar.view.bounds.width)
        #expect(drawer.card.layer.cornerRadius == CmuxMobileTheme.standard.metrics.sidebarCardRadius)
        // Unfolded again: back over a still card, still open.
        drawer.layout(.wide)
        #expect(drawer.controller.overlays)
        #expect(drawer.model.isOpen)
        #expect(drawer.sidebarIsInFront)
        #expect(drawer.card.transform == .identity)
        #expect(drawer.sidebar.view.transform.tx == 0)
        #expect(drawer.card.layer.cornerRadius == 0)
    }

    @Test func thePhoneLayoutStillPushesTheCard() {
        let drawer = drawer(.phone)
        defer { drawer.window.isHidden = true }
        #expect(!drawer.controller.overlays)
        drawer.model.open()
        #expect(drawer.card.transform.tx == drawer.sidebar.view.bounds.width)
        #expect(drawer.sidebar.view.transform.tx == 0)
        #expect(drawer.sidebar.view.layer.shadowOpacity == 0)
    }

    @Test(arguments: [false, true])
    func resizingAnIPadPreservesDrawerProgressAndCumulativePan(startOpen: Bool) {
        let drawer = drawer(.wide)
        defer { drawer.window.isHidden = true }
        drawer.controller.traitOverrides.userInterfaceIdiom = .pad
        drawer.controller.updateTraitsIfNeeded()
        drawer.resize(width: 820)
        let oldWidth = drawer.sidebar.view.bounds.width
        if startOpen { drawer.model.open() }
        let translation = (startOpen ? -oldWidth : oldWidth) / 2
        drawer.model.beginTracking()
        drawer.model.track(translationX: translation)
        drawer.resize(width: 420)
        let newWidth = drawer.sidebar.view.bounds.width
        #expect(newWidth < oldWidth)
        #expect(abs(drawer.model.progress - 0.5) < 0.001)
        #expect(abs(drawer.sidebar.view.transform.tx + newWidth / 2) < 0.001)
        drawer.layout(.phone)
        drawer.model.track(translationX: translation + 20)
        #expect(abs(drawer.card.transform.tx - (newWidth / 2 + 20)) < 0.001)
        drawer.model.endTracking(velocityX: 0)
        #expect(drawer.model.isOpen)
        #expect(drawer.card.transform.tx == newWidth)
    }

    @Test func resizingAnIPadDuringASpringKeepsTheDestination() {
        let drawer = drawer(.wide)
        defer { drawer.window.isHidden = true }
        drawer.controller.traitOverrides.userInterfaceIdiom = .pad
        drawer.controller.updateTraitsIfNeeded()
        drawer.resize(width: 820)
        drawer.controller.reducesMotion = { false }
        drawer.model.open()
        // Finish a restarted spring synchronously, without depending on the display refresh rate.
        drawer.controller.reducesMotion = { true }
        drawer.resize(width: 420)
        #expect(drawer.model.isOpen)
        #expect(drawer.sidebar.view.transform.tx == 0)
        #expect(drawer.model.progress == 1)
        drawer.controller.reducesMotion = { false }
        drawer.model.close()
        drawer.controller.reducesMotion = { true }
        drawer.resize(width: 820)
        #expect(drawer.sidebar.view.isHidden)
        #expect(drawer.model.progress == 0)
    }
}
#endif
