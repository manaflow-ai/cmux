import Foundation
import Testing

#if os(iOS)
import UIKit
@testable import CmuxMobileShell

/// The shell's tab bar enforcer hid the bar from inside SwiftUI's update (`updateUIViewController`),
/// which changed every tab's safe area while SwiftUI was computing the views that read it: two
/// "Cycle detected through attribute" errors on every workspace open (2026-12-04 hang tour). A
/// change from an update now lands on the main queue's next turn, once, with the last value.
@MainActor @Suite struct TabBarEnforcerAfterUpdateTests {
    func mounted() -> (UITabBarController, TabBarVisibilityEnforcer.Controller) {
        let tabs = UITabBarController()
        let page = UIViewController()
        tabs.viewControllers = [page, UIViewController()]
        tabs.selectedIndex = 0
        let enforcer = TabBarVisibilityEnforcer.Controller()
        page.addChild(enforcer)
        page.view.addSubview(enforcer.view)
        enforcer.didMove(toParent: page)
        return (tabs, enforcer)
    }

    func nextTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func anUpdateHidesTheBarAfterTheUpdateNotDuringIt() async {
        let (tabs, enforcer) = mounted()
        enforcer.update(hidden: true, animated: false)
        #expect(!tabs.isTabBarHidden)
        await nextTurn()
        #expect(tabs.isTabBarHidden)
        #expect(tabs.tabBar.accessibilityElementsHidden)
        #expect(!tabs.tabBar.isUserInteractionEnabled)
    }

    @Test func updatesInOneTurnApplyOnceWithTheLastValue() async {
        let (tabs, enforcer) = mounted()
        enforcer.update(hidden: true, animated: false)
        enforcer.update(hidden: false, animated: false)
        await nextTurn()
        #expect(!tabs.isTabBarHidden)
        #expect(tabs.tabBar.isUserInteractionEnabled)
    }

    @Test func aTabThatIsNotSelectedLeavesTheBarAlone() async {
        let (tabs, enforcer) = mounted()
        tabs.selectedIndex = 1
        enforcer.update(hidden: true, animated: false)
        await nextTurn()
        #expect(!tabs.isTabBarHidden)
    }

    /// In a window, so a move can animate.
    func shown() -> (UIWindow, UITabBarController, TabBarVisibilityEnforcer.Controller) {
        let (tabs, enforcer) = mounted()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = tabs
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (window, tabs, enforcer)
    }

    /// Pushing a workspace on an iPhone: the bar slides away, as before.
    @Test func anAnimatedChangeAnimates() async {
        let (window, tabs, enforcer) = shown()
        defer { window.isHidden = true }
        enforcer.update(hidden: true, animated: true)
        await nextTurn()
        #expect(tabs.isTabBarHidden)
        #expect(enforcer.lastMove?.animated == true)
    }

    /// A fold on iPhone Duo: the size classes change, which updates the enforcer in an animated
    /// transaction with the bar unchanged, and the shell then hides the bar in a transaction
    /// without animation, in the same turn. The bar goes at once: animated in the middle of
    /// the window's move to the other display, its glass left two empty platters on screen.
    @Test func aChangeMovesAsTheUpdateThatMadeItAsked() async {
        let (window, tabs, enforcer) = shown()
        defer { window.isHidden = true }
        enforcer.update(hidden: false, animated: true)
        enforcer.update(hidden: true, animated: false)
        await nextTurn()
        #expect(tabs.isTabBarHidden)
        #expect(enforcer.lastMove?.hidden == true)
        #expect(enforcer.lastMove?.animated == false)
        // An animated update after it in the turn, with the same value, does not animate it.
        enforcer.update(hidden: false, animated: false)
        enforcer.update(hidden: false, animated: true)
        await nextTurn()
        #expect(!tabs.isTabBarHidden)
        #expect(enforcer.lastMove?.animated == false)
    }
}
#endif
