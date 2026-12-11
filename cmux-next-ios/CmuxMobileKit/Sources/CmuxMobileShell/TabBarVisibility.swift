#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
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
            }, hidesOnPush: { [shell, tab, layoutClass] in tab == .workspaces && layoutClass != .wide && !shell.tabBarPressed }))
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
    /// A workspace pushed on this tab's stack now would hide the bar (``TabBarEarlyHide``): the
    /// Workspaces tab in the phone layout, with no finger on the bar.
    let hidesOnPush: @MainActor () -> Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hidden = hidden
        controller.pressed = pressed
        controller.hidesOnPush = hidesOnPush
        controller.followEarlyHide()
        controller.applyAfterUpdate(animated: !context.transaction.disablesAnimations)
    }

    final class Controller: UIViewController {
        var hidden = false {
            didSet {
                #if DEBUG
                if hidden != oldValue {
                    hideAsked = hidden ? ContinuousClock.now : nil
                    hideWaited = false
                }
                #endif
            }
        }
        #if DEBUG
        /// When the shell asked for the hide still to apply (the tab bar probe's `lag`).
        private var hideAsked: ContinuousClock.Instant?
        /// That hide waited for a finger on the bar (``TabBarHold``; the probe's `waited`).
        private var hideWaited = false
        #endif
        var pressed: (@MainActor (Bool) -> Void)?
        var hidesOnPush: (@MainActor () -> Bool)?
        private var followsEarlyHide = false

        /// `devswitch.shell.tabBarHide` = `before`: this tab's bar hides before the shell's path grows.
        func followEarlyHide() {
            guard TabBarEarlyHide.isOn, !followsEarlyHide else { return }
            followsEarlyHide = true
            TabBarEarlyHide.follow { [weak self] in
                guard let self else { return false }
                self.hideEarly()
                return true
            }
        }

        /// A workspace is about to be pushed (the path is still empty, so the layout this starts
        /// lays out the list alone and no push begins inside it): the bar hides now, and the page
        /// SwiftUI builds next is built once, for the screen without the bar. SwiftUI's update then
        /// asks for the same value (`applyAfterUpdate`, nothing to do), or for the bar back if the
        /// push did not happen. A show, and every other hide, goes through `applyAfterUpdate` as before.
        private func hideEarly() {
            guard view.window != nil, !hidden, pendingAnimated == nil, let hidesOnPush, hidesOnPush() else { return }
            hidden = true
            apply(animated: true)
        }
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
            // The chat open bench: hiding the bar lays the tab out at once, and the push starts inside that.
            let openMark = ChatOpenTrace.mark()
            defer { ChatOpenTrace.end("shell.tabBar", openMark) }
            guard let tabs = tabBarController else { return }
            let bar = tabs.tabBar
            let watch = TabBarTouchWatch.on(bar)
            watch.follow(self)
            guard let selected = tabs.selectedViewController, isDescendant(of: selected) else { return }
            if tabs.isTabBarHidden != hidden || bar.accessibilityElementsHidden != hidden
                || bar.isUserInteractionEnabled == hidden {
                // Never under a finger, nor while the lift's release and selection still move
                // (``TabBarHold``): the hide waits, and applies again then. With no finger on
                // the bar nothing is held, and it hides here at once, as before.
                if hidden, watch.hold.holds {
                    tabBarLog.info("tab bar hide waits for the finger on it to lift and the bar to settle")
                    #if DEBUG
                    hideWaited = true
                    #endif
                    return
                }
                tabBarLog.info("tab bar \(self.hidden ? "hidden" : "shown", privacy: .public) by the shell")
                if tabs.isTabBarHidden != hidden { tabs.setTabBarHidden(hidden, animated: animated && view.window != nil) }
                bar.accessibilityElementsHidden = hidden
                bar.isUserInteractionEnabled = !hidden
            }
            #if DEBUG
            if hidden, let asked = hideAsked {
                TabBarProbe.lastHide = (lag: ContinuousClock.now - asked, waited: hideWaited)
                hideAsked = nil
            }
            #endif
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

/// `devswitch.shell.tabBarHide` = `before` (read once a launch; `after`, today's, by default).
///
/// A workspace row's tap grows the stack's path. Today the bar hides a main-queue turn after
/// SwiftUI's update for that (`applyAfterUpdate`): the update builds the workspace page for the
/// safe area with the bar, the hide changes the safe area, and the page's views that read it
/// (the tab page, the transcript, the composer's accessory) are evaluated and laid out again, all
/// in the frame of the tap (the open bench counted each of them three times in that frame,
/// 2026-12-11). On, ``ShellModel/workspacesPath`` tells this before it grows from empty: the
/// Workspaces tab's enforcer hides its bar then, while the list is still the only page. A path's
/// setter runs from a tap's action or a link, never inside a view update, so the hide changes no
/// safe area under a view being computed (the cycle `applyAfterUpdate` avoids). Hiding it after
/// the path changed, still before the update, was tried first and was worse: the layout the hide
/// starts ran SwiftUI's update and the push inside itself, and the page's views ran 8 times.
@MainActor
enum TabBarEarlyHide {
    static let isOn = DevSwitch.shellTabBarHide.current() == "before"
    /// Each enforcer's hide; false once its controller is gone.
    private static var followers: [@MainActor () -> Bool] = []

    static func follow(_ hide: @escaping @MainActor () -> Bool) {
        followers.append(hide)
    }

    static func pathWillGrow() {
        guard isOn, !followers.isEmpty else { return }
        followers = followers.filter { $0() }
    }
}

/// Watches the root tab bar's touches without taking, delaying or cancelling any, and holds the
/// bar while a finger is on it (``TabBarHold``).
///
/// iOS 26 draws a pressed tab item larger (its glass lens). Hiding the bar under that press
/// (`setTabBarHidden`, as the shell does when a tab's stack is pushed on) left the selected
/// item drawn 1.16x its size, clipped by its pill, once the bar showed again, until another tab
/// was picked (Aziz, 2026-12-06). Changing it as the finger lifts on another item, while the
/// release and the glass move to it, leaves that item the same way. The watch reports the hold to
/// the shell (``ShellModel/tabBarPressed``, which keeps the bar), and when it ends each
/// ``TabBarVisibilityEnforcer`` on the bar applies its value again.
final class TabBarTouchWatch: UIGestureRecognizer {
    /// From the first finger down on the bar until the release settles after the last lift.
    let hold: TabBarHold
    /// How the last press ended, `ended` or `cancelled` (the DEBUG tab bar probe shows it).
    private(set) var lastEnd = "none"
    private let enforcers = NSHashTable<TabBarVisibilityEnforcer.Controller>.weakObjects()
    private var down = false

    /// The bar's watch, added the first time it is asked for.
    static func on(_ bar: UITabBar) -> TabBarTouchWatch {
        if let watch = bar.gestureRecognizers?.lazy.compactMap({ $0 as? TabBarTouchWatch }).first { return watch }
        let watch = TabBarTouchWatch(hold: TabBarHold())
        bar.addGestureRecognizer(watch)
        return watch
    }

    init(hold: TabBarHold) {
        self.hold = hold
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        hold.changed = { [weak self] held in
            guard let self else { return }
            for enforcer in self.enforcers.allObjects {
                enforcer.pressed?(held)
                if !held { enforcer.applyAfterUpdate(animated: true) }
            }
        }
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
        guard !down else { return }
        down = true
        hold.pressBegan()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event, how: "ended") }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event, how: "cancelled") }

    /// The last finger on the bar is up, or the system cancelled the touches: the hold's settle
    /// starts, and the watch fails so UIKit resets it for the next press.
    private func lift(_ touches: Set<UITouch>, _ event: UIEvent, how: String) {
        let stillDown = (event.touches(for: self) ?? []).contains { touch in
            !touches.contains(touch) && touch.phase != .ended && touch.phase != .cancelled
        }
        guard !stillDown else { return }
        lastEnd = how
        release()
        state = .failed
    }

    /// UIKit reset the watch with a finger still counted down (it was disabled, or its bar left
    /// the window): that press is over too.
    override func reset() {
        super.reset()
        release()
    }

    private func release() {
        guard down else { return }
        down = false
        hold.pressEnded()
    }
}

/// The root tab bar's hold: from a finger down on the bar until ``settleTime`` after the last
/// one lifts (or the system cancels it), so the bar is never hidden or changed under a press or
/// while the lift's release and selection glass still move (``TabBarTouchWatch``). With no finger
/// on the bar nothing is held, and a pushed page hides the bar at once, as before.
@MainActor
final class TabBarHold {
    /// The lift's release: the item springs back and the selection glass comes to rest on the item
    /// lifted on (iPhone 17 Pro Max simulators, from the UI tests' recordings: iOS 27.2 median
    /// 0.38 s after the lift, 38 presses; iOS 26.5 median 0.48 s, 27 presses), so the bar may hide
    /// once it is still.
    nonisolated static let settleTime: Duration = .milliseconds(500)

    /// A finger is down on the bar.
    private(set) var isPressed = false
    /// The bar is held: a finger is down on it, or lifted under ``settleTime`` ago.
    private(set) var holds = false
    /// The hold started (true) or ended (false).
    var changed: (@MainActor (Bool) -> Void)?
    let settleTime: Duration
    private let clock: any Clock<Duration>
    private var settling: Task<Void, Never>?

    init(settleTime: Duration = TabBarHold.settleTime, clock: any Clock<Duration> = ContinuousClock()) {
        self.settleTime = settleTime
        self.clock = clock
    }

    /// The first finger went down on the bar: held, and a lift's settle in progress is dropped.
    func pressBegan() {
        guard !isPressed else { return }
        isPressed = true
        settling?.cancel()
        settling = nil
        guard !holds else { return }
        holds = true
        changed?(true)
    }

    /// The last finger lifted or was cancelled: the hold ends ``settleTime`` later, unless another
    /// press starts first.
    func pressEnded() {
        guard isPressed else { return }
        isPressed = false
        settling?.cancel()
        let clock = clock, settleTime = settleTime
        // An intentional, bounded UI delay on the injected clock (the release's own animation),
        // not a sync wait.
        settling = Task { [weak self] in
            do { try await clock.sleep(for: settleTime) } catch { return }
            guard let self, !Task.isCancelled, !self.isPressed else { return }
            self.settling = nil
            self.holds = false
            self.changed?(false)
        }
    }
}
#endif
