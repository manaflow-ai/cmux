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
        enforcer.hidden = true
        enforcer.applyAfterUpdate(animated: false)
        #expect(!tabs.isTabBarHidden)
        await nextTurn()
        #expect(tabs.isTabBarHidden)
        #expect(tabs.tabBar.accessibilityElementsHidden)
        #expect(!tabs.tabBar.isUserInteractionEnabled)
    }

    @Test func updatesInOneTurnApplyOnceWithTheLastValue() async {
        let (tabs, enforcer) = mounted()
        enforcer.hidden = true
        enforcer.applyAfterUpdate(animated: false)
        enforcer.hidden = false
        enforcer.applyAfterUpdate(animated: false)
        await nextTurn()
        #expect(!tabs.isTabBarHidden)
        #expect(tabs.tabBar.isUserInteractionEnabled)
    }

    @Test func aTabThatIsNotSelectedLeavesTheBarAlone() async {
        let (tabs, enforcer) = mounted()
        tabs.selectedIndex = 1
        enforcer.hidden = true
        enforcer.applyAfterUpdate(animated: false)
        await nextTurn()
        #expect(!tabs.isTabBarHidden)
    }
}
#endif
