#if os(iOS)
import OSLog
import SwiftUI
import UIKit

private let tabBarLog = Logger(subsystem: "dev.cmux.mobile", category: "tabbar")

/// One tab's root tab bar, shown or hidden by ``ShellModel/showsTabBar(on:)``:
/// the only thing that decides it. Applied by `ShellTabs` to each tab's
/// content, outside its navigation stack.
///
/// SwiftUI's `.toolbar(_:for: .tabBar)` alone is not enough. It drops the
/// hide when a tab is selected and pushed on in one update (a link, a
/// notification tap, the Feed's terminal events, the launch restore): the
/// pushed screen then shows over the bar. So the same value also goes to
/// the tab bar controller itself, every time SwiftUI could have changed it.
struct TabBarVisibility: ViewModifier {
    let shell: ShellModel
    let tab: RootTab

    func body(content: Content) -> some View {
        let shows = shell.showsTabBar(on: tab)
        content
            .toolbar(shows ? .visible : .hidden, for: .tabBar)
            .background(TabBarVisibilityEnforcer(hidden: !shows))
    }
}

/// Sets `UITabBarController.isTabBarHidden` to the shell's value for the tab
/// it sits in, when that tab is on screen: after each update, when the tab
/// appears, and on each layout (SwiftUI's own tab bar changes lay the tab out
/// again).
struct TabBarVisibilityEnforcer: UIViewControllerRepresentable {
    let hidden: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(hidden: hidden, animated: !context.transaction.disablesAnimations)
    }

    final class Controller: UIViewController {
        /// The shell's value, from SwiftUI's last update.
        private(set) var hidden = false
        /// Whether the update that last changed `hidden` animates (its transaction's).
        private var animatesChange = true
        /// A change from an update waits for the update to end (`update(hidden:animated:)`).
        private var pending = false
        /// The bar's last move: where it went and whether it animated (tests).
        private(set) var lastMove: (hidden: Bool, animated: Bool)?

        /// From SwiftUI's update: the change lands on the main queue's next turn, once the
        /// update is over. Hiding the bar there changed every tab's safe area while SwiftUI
        /// was still computing the views that read it, which logged "Cycle detected through
        /// attribute" twice on every workspace open and made SwiftUI break the cycle at a
        /// value of its choosing. One request per turn; the last update's value wins, and it
        /// moves as the update that changed it asked. Other updates in the turn do not make it
        /// animate: a fold changes the size classes, which updates every representable in an
        /// animated transaction, just before the shell hides the bar in one without animation.
        func update(hidden: Bool, animated: Bool) {
            if hidden != self.hidden {
                self.hidden = hidden
                animatesChange = animated
            }
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending else { return }
                self.pending = false
                self.apply(animated: self.animatesChange)
            }
        }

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

        /// Only the selected tab decides: a hidden tab's stack says nothing
        /// about the bar on screen.
        ///
        /// `setTabBarHidden` only moves the bar out of sight: its buttons stay
        /// in the accessibility tree (VoiceOver reached Home and Workspaces
        /// over a workspace) and at their frames. So a hidden bar is also
        /// hidden from accessibility and takes no touches, and a shown one
        /// gets both back; the three are set together every time.
        func apply(animated: Bool) {
            guard let tabs = tabBarController, let selected = tabs.selectedViewController,
                  isDescendant(of: selected) else { return }
            let bar = tabs.tabBar
            guard tabs.isTabBarHidden != hidden || bar.accessibilityElementsHidden != hidden
                || bar.isUserInteractionEnabled == hidden else { return }
            let animated = animated && view.window != nil
            tabBarLog.info("tab bar \(self.hidden ? "hidden" : "shown", privacy: .public) by the shell\(animated ? "" : " at once", privacy: .public)")
            if tabs.isTabBarHidden != hidden {
                tabs.setTabBarHidden(hidden, animated: animated)
                lastMove = (hidden, animated)
            }
            bar.accessibilityElementsHidden = hidden
            bar.isUserInteractionEnabled = !hidden
        }

        private func isDescendant(of ancestor: UIViewController) -> Bool {
            var current: UIViewController? = self
            while let controller = current {
                if controller === ancestor { return true }
                current = controller.parent
            }
            return false
        }
    }
}
#endif
