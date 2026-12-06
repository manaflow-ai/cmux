#if os(iOS)
import CmuxMobileDesign
import OSLog
import SwiftUI
import UIKit

private let tabBarLog = Logger(subsystem: "dev.cmux.mobile", category: "tabbar")

/// One tab's root tab bar, shown or hidden by ``ShellModel/showsTabBar(on:layout:)``:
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
    /// The layout `WorkspacesScreen` picks its container from, read here in the same update.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass

    func body(content: Content) -> some View {
        let shows = shell.showsTabBar(on: tab, layout: layoutClass)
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
        controller.hidden = hidden
        controller.applyAfterUpdate(animated: !context.transaction.disablesAnimations)
    }

    final class Controller: UIViewController {
        var hidden = false
        /// A change from an update waits for the update to end (`applyAfterUpdate`).
        private var pendingAnimated: Bool?
        /// `apply` is moving the bar. Moving it lays the tab container out at once, and a tab
        /// that just came on screen (the stack iPhone Duo's fold builds) lays this view out in
        /// that pass, before the tab bar controller reports the new value: `apply` ran again from
        /// `viewDidLayoutSubviews`, moved the bar again, and recursed until the stack ran out.
        private var applying = false

        /// From SwiftUI's update: the change lands on the main queue's next turn, once the
        /// update is over. Hiding the bar there changed every tab's safe area while SwiftUI
        /// was still computing the views that read it, which logged "Cycle detected through
        /// attribute" twice on every workspace open and made SwiftUI break the cycle at a
        /// value of its choosing. One request per turn; the last update's value wins.
        func applyAfterUpdate(animated: Bool) {
            if pendingAnimated != nil {
                pendingAnimated = pendingAnimated == true || animated
                return
            }
            pendingAnimated = animated
            DispatchQueue.main.async { [weak self] in
                guard let self, let animated = self.pendingAnimated else { return }
                self.pendingAnimated = nil
                self.apply(animated: animated)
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
            guard !applying else { return }
            applying = true
            defer { applying = false }
            guard let tabs = tabBarController, let selected = tabs.selectedViewController,
                  isDescendant(of: selected) else { return }
            let bar = tabs.tabBar
            guard tabs.isTabBarHidden != hidden || bar.accessibilityElementsHidden != hidden
                || bar.isUserInteractionEnabled == hidden else { return }
            tabBarLog.info("tab bar \(self.hidden ? "hidden" : "shown", privacy: .public) by the shell")
            if tabs.isTabBarHidden != hidden { tabs.setTabBarHidden(hidden, animated: animated && view.window != nil) }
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
