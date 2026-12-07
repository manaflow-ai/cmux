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
            .background(TabBarVisibilityEnforcer(hidden: !shows, pressed: { [shell] in
                if shell.tabBarPressed != $0 { shell.tabBarPressed = $0 }
            }))
    }
}

/// Sets `UITabBarController.isTabBarHidden` to the shell's value for the tab
/// it sits in, when that tab is on screen: after each update, when the tab
/// appears, and on each layout (SwiftUI's own tab bar changes lay the tab out
/// again).
struct TabBarVisibilityEnforcer: UIViewControllerRepresentable {
    let hidden: Bool
    /// A finger went down on the bar (true), or the last one lifted or was cancelled (false):
    /// ``TabBarTouchWatch``, for ``ShellModel/tabBarPressed``.
    let pressed: @MainActor (Bool) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hidden = hidden
        controller.pressed = pressed
        controller.applyAfterUpdate(animated: !context.transaction.disablesAnimations)
    }

    final class Controller: UIViewController {
        var hidden = false
        var pressed: (@MainActor (Bool) -> Void)?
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
            guard let tabs = tabBarController else { return }
            let bar = tabs.tabBar
            let watch = TabBarTouchWatch.on(bar)
            watch.follow(self)
            guard let selected = tabs.selectedViewController, isDescendant(of: selected) else { return }
            guard tabs.isTabBarHidden != hidden || bar.accessibilityElementsHidden != hidden
                || bar.isUserInteractionEnabled == hidden else { return }
            // Never under a finger, nor while the lift's release and selection still move
            // (``ShellModel/tabBarPressed``): the hide waits, and applies again then
            // (``TabBarTouchWatch``).
            if hidden, watch.holdsBar {
                tabBarLog.info("tab bar hide waits for the finger on it to lift and the bar to settle")
                return
            }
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

/// Watches the root tab bar's touches without taking, delaying or cancelling any: a finger
/// down on the bar, and the last one lifting or being cancelled (the system took the screen).
///
/// iOS 26 draws a pressed tab item larger (its glass lens). Hiding the bar under that press
/// (`setTabBarHidden`, as the shell does when a tab's stack is pushed on) left the selected
/// item drawn 1.16x its size, clipped by its pill, once the bar showed again, until another tab
/// was picked (Aziz, 2026-12-06). Changing it as the finger lifts on another item, while the
/// release and the glass move to it, leaves that item the same way. So the bar is held
/// (``holdsBar``) from the touch until ``settleTime`` after the lift: the watch reports it to the
/// shell (``ShellModel/tabBarPressed``, which keeps the bar), and when the hold ends each
/// ``TabBarVisibilityEnforcer`` on the bar applies its value again.
final class TabBarTouchWatch: UIGestureRecognizer {
    /// How long after the lift the bar stays held: the pressed item's release and the selection's
    /// glass moving to the item lifted on take about 0.3 s.
    static let settleTime: Duration = .milliseconds(500)

    /// A finger is down on the bar.
    private(set) var isPressed = false
    /// The bar is held: a finger is down on it, or lifted under ``settleTime`` ago.
    private(set) var holdsBar = false
    /// How the last press ended, `ended` or `cancelled` (the DEBUG tab bar probe shows it).
    private(set) var lastEnd = "none"
    private let enforcers = NSHashTable<TabBarVisibilityEnforcer.Controller>.weakObjects()
    private var settling: Task<Void, Never>?

    /// The bar's watch, added the first time it is asked for.
    static func on(_ bar: UITabBar) -> TabBarTouchWatch {
        if let watch = bar.gestureRecognizers?.lazy.compactMap({ $0 as? TabBarTouchWatch }).first { return watch }
        let watch = TabBarTouchWatch(target: nil, action: nil)
        bar.addGestureRecognizer(watch)
        return watch
    }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    /// An enforcer on this bar: told when the hold starts and applies again when it ends.
    func follow(_ enforcer: TabBarVisibilityEnforcer.Controller) {
        if !enforcers.contains(enforcer) { enforcers.add(enforcer) }
    }

    // Beside every other recognizer: it never recognizes, prevents one, or waits for one.
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func shouldRequireFailure(of otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !isPressed else { return }
        isPressed = true
        settling?.cancel()
        settling = nil
        guard !holdsBar else { return }
        holdsBar = true
        report(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event, how: "ended") }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event, how: "cancelled") }

    /// The last finger on the bar is up: fail, so UIKit resets the watch (``reset()``).
    private func lift(_ touches: Set<UITouch>, _ event: UIEvent, how: String) {
        let stillDown = (event.touches(for: self) ?? []).contains { touch in
            !touches.contains(touch) && touch.phase != .ended && touch.phase != .cancelled
        }
        guard !stillDown else { return }
        lastEnd = how
        state = .failed
    }

    /// The press is over: the hold ends ``settleTime`` later, unless another press starts first.
    override func reset() {
        super.reset()
        guard isPressed else { return }
        isPressed = false
        settling?.cancel()
        settling = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleTime)
            guard let self, !Task.isCancelled, !self.isPressed else { return }
            self.settling = nil
            self.holdsBar = false
            self.report(false)
            for enforcer in self.enforcers.allObjects { enforcer.applyAfterUpdate(animated: true) }
        }
    }

    private func report(_ held: Bool) {
        for enforcer in enforcers.allObjects { enforcer.pressed?(held) }
    }
}
#endif
