#if canImport(UIKit)
public import UIKit

/// Keeps a keyboard-docked composer on its screen while a navigation pop carries the screen away.
///
/// When a back swipe (or the back button) pops a screen whose text field holds the keyboard, UIKit
/// slides the keyboard out with the screen as one piece, and as the pop starts it posts the keyboard
/// hiding (`keyboardWillHide`, an end frame below the screen). The field stays first responder. A
/// composer that follows those notifications dropped to its resting place in the keyboard's 0.35 s
/// animation while the keyboard went on sliding with the screen; a cancelled swipe then brought it
/// back up in one jump (Aziz, 2026-12-17: "weird composer bar behavior when I slowly navigate back").
/// The composer belongs to the screen, as the keyboard does: it stays where it is and slides with it.
///
/// Feed it every keyboard frame the composer would follow (``holds(keyboardEnd:)``). While a pop that
/// takes this view's screen off its navigation stack runs, and after a cancelled one until the
/// keyboard is back where it was, it says to ignore them:
///
/// - the pop finishes: the screen is gone; ``onRelease`` runs so the composer settles off screen on
///   the keyboard as it is now (hidden), for when the screen shows again;
/// - the pop is cancelled: UIKit shows the keyboard again once the screen is back, after an end frame
///   of its own (iOS 27.2: a 301 pt keyboard, then the 328 pt one). The first frame that equals the one
///   held ends the hold, and the composer follows it as usual: it is already there. Without one in
///   ``returnWindow`` (the keyboard did not come back), ``onRelease`` runs.
@MainActor
public final class MobileKeyboardPopHold {
    private weak var view: UIView?
    /// Runs when the hold ends without a matching keyboard frame: re-read the keyboard as it is now.
    public var onRelease: (() -> Void)?

    private enum State {
        case idle
        /// A pop carries the screen; `held` is the last keyboard frame followed before it.
        case popping(held: CGRect?)
        /// The pop was cancelled; waiting for the keyboard to come back to `held`.
        case returning(held: CGRect?, serial: Int)
    }

    private var state = State.idle
    /// The last keyboard end frame the composer followed.
    private var followed: CGRect?
    private var serial = 0
    /// How long after a cancelled pop the hold waits for the keyboard to come back.
    public static let returnWindow: TimeInterval = 0.6

    public init(view: UIView) {
        self.view = view
    }

    /// Whether keyboard frames are held now (a pop carries the screen, or the keyboard is on its way
    /// back after a cancelled one).
    public var isHolding: Bool {
        if case .idle = state { return false }
        return true
    }

    /// Whether to ignore a keyboard notification whose end frame is `end` (screen coordinates, as
    /// posted). Call it with every frame the composer follows, before following it.
    public func holds(keyboardEnd end: CGRect) -> Bool {
        switch state {
        case .popping:
            return true
        case let .returning(held, _):
            guard let held, Self.same(held, end) else { return held != nil }
            state = .idle
            followed = end
            return false
        case .idle:
            guard let view, let pop = Self.popCarrying(view) else {
                followed = end
                return false
            }
            state = .popping(held: followed)
            pop.animate(alongsideTransition: nil) { [weak self] context in
                MainActor.assumeIsolated { self?.popEnded(cancelled: context.isCancelled) }
            }
            return true
        }
    }

    /// Whether to ignore a keyboard notification (``holds(keyboardEnd:)`` with its end frame).
    public func holds(_ note: Notification) -> Bool {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else {
            return isHolding
        }
        return holds(keyboardEnd: end)
    }

    private func popEnded(cancelled: Bool) {
        guard case let .popping(held) = state else { return }
        guard cancelled, view?.window != nil, held != nil else {
            state = .idle
            onRelease?()
            return
        }
        serial += 1
        let mine = serial
        state = .returning(held: held, serial: mine)
        // A deadline, not a sync: the keyboard may never come back (another field took it).
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.returnWindow))
            guard let self, case let .returning(_, current) = self.state, current == mine else { return }
            self.state = .idle
            self.onRelease?()
        }
    }

    /// The navigation transition that takes `view`'s screen off its navigation stack, if one runs:
    /// the screen (the view controller just under a navigation controller in the responder chain) is
    /// its from view controller. During a pop the screen has already left `viewControllers`, so the
    /// navigation controller is found up the responder chain, not through `navigationController`.
    public static func popCarrying(_ view: UIView) -> UIViewControllerTransitionCoordinator? {
        var screen: UIViewController?
        var responder: UIResponder? = view
        while let current = responder {
            if let navigation = current as? UINavigationController {
                if let screen, let coordinator = navigation.transitionCoordinator,
                   coordinator.viewController(forKey: .from) === screen,
                   coordinator.viewController(forKey: .to) !== screen {
                    return coordinator
                }
                screen = navigation
            } else if let controller = current as? UIViewController {
                screen = controller
            }
            responder = current.next
        }
        return nil
    }

    private static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }
}
#endif
