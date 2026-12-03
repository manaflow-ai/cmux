import SwiftUI
import UIKit

/// One tab's tab bar, shown or hidden by one value: whether the tab's path holds a page that
/// takes the whole screen (`Route.hidesTabBar`). Applied by `MainTabs` to each tab's navigation
/// stack, from outside it.
///
/// SwiftUI's `.toolbar(_:for: .tabBar)` alone is not enough. It drops the hide when a tab is
/// selected and pushed on in one update (a link, a notification, a launch that restores a page):
/// the pushed page then shows over the bar. So the same value also goes to the tab bar
/// controller itself, every time SwiftUI could have changed it.
struct TabBarVisibility: ViewModifier {
    let isHidden: Bool

    func body(content: Content) -> some View {
        content
            .toolbar(isHidden ? .hidden : .visible, for: .tabBar)
            .background(TabBarVisibilityEnforcer(isHidden: isHidden))
    }
}

/// Sets `UITabBarController.isTabBarHidden` to the tab's value while that tab is on screen: on
/// each update, when the tab appears, and on each layout (SwiftUI's own tab bar changes lay the
/// tab out again).
private struct TabBarVisibilityEnforcer: UIViewControllerRepresentable {
    let isHidden: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isHidden = isHidden
        controller.apply(animated: !context.transaction.disablesAnimations)
    }

    final class Controller: UIViewController {
        var isHidden = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply(animated: false)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply(animated: false)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            apply(animated: false)
        }

        /// Only the selected tab decides: a tab that is not on screen says nothing about the bar.
        ///
        /// Hiding the bar only moves it out of sight: its buttons stay in the accessibility tree
        /// and at their frames. So a hidden bar is also hidden from accessibility and takes no
        /// touches, and a shown one gets both back; the three are set together.
        func apply(animated: Bool) {
            guard let tabs = tabBarController, let selected = tabs.selectedViewController,
                  isInside(selected) else { return }
            let bar = tabs.tabBar
            guard tabs.isTabBarHidden != isHidden || bar.accessibilityElementsHidden != isHidden
                || bar.isUserInteractionEnabled == isHidden else { return }
            if tabs.isTabBarHidden != isHidden {
                // A page pushed over the tab: the bar goes at once, not fading over the page
                // coming in. It comes back animated when the page leaves.
                tabs.setTabBarHidden(isHidden, animated: animated && !isHidden && view.window != nil)
            }
            bar.accessibilityElementsHidden = isHidden
            bar.isUserInteractionEnabled = !isHidden
        }

        private func isInside(_ ancestor: UIViewController) -> Bool {
            var current: UIViewController? = self
            while let controller = current {
                if controller === ancestor { return true }
                current = controller.parent
            }
            return false
        }
    }
}
