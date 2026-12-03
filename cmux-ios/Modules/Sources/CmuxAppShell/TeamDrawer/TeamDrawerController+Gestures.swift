import UIKit

// Who gets a rightward swipe: the team drawer's pan against Back, open row actions, sideways
// scrollers and the lists' own scrolling.
//
// - On a tab's root a rightward pan opens the drawer; no list has leading swipe actions.
// - On a pushed page the swipe is the system's Back: the pan never begins there and waits for
//   the navigation pop recognizers.
// - While a list row's swipe actions are open, a rightward swipe closes them and never opens the
//   drawer (as Mail and Messages do).
// - A touch inside something that scrolls sideways (a code card, a chip row, a terminal) scrolls it.
extension TeamDrawerController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else { return true }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > 1.5 * abs(velocity.y) else { return false }
        if model.isOpen {
            return velocity.x < 0
        }
        guard velocity.x > 0 else { return false }
        return mayOpen(at: pan.location(in: view))
    }

    /// Whether a rightward pan at `location` may open the closed drawer.
    func mayOpen(at location: CGPoint) -> Bool {
        guard model.allowsInteractiveOpen else { return false }
        guard !touchIsInPushedScreen(location), !touchIsInHorizontalScroller(location) else { return false }
        return !rowActionsAreOpen()
    }

    /// While a row's swipe actions are open, a rightward swipe closes them instead of opening the
    /// drawer. The list closes its own row on the touch (UIKit); this only says one was open.
    private func rowActionsAreOpen() -> Bool {
        listRowOpenAtTouchDown || OpenListRows.hasOpenRow(in: contentController.view)
    }

    func noteTouchDown() {
        // Only where the drawer could open (closed, on a tab root): no tree walk elsewhere.
        listRowOpenAtTouchDown = !model.isOpen && model.allowsInteractiveOpen
            && OpenListRows.hasOpenRow(in: contentController.view)
    }

    /// The drawer only opens from a tab root. Any navigation controller under the touch with
    /// something to pop (a conversation, a workspace, a settings page, in any tab's stack) owns
    /// the rightward swipe for its back gesture, so this does not depend on each stack reporting
    /// its depth to the shell.
    private func touchIsInPushedScreen(_ point: CGPoint) -> Bool {
        var responder: UIResponder? = view.hitTest(point, with: nil)
        while let current = responder, current !== self {
            if let navigation = current as? UINavigationController, navigation.viewControllers.count > 1 {
                return true
            }
            responder = current.next
        }
        return false
    }

    /// Pushed screens keep the system back swipe: the drawer pan waits for the navigation pop
    /// recognizers to fail.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === pan else { return false }
        if other is UIScreenEdgePanGestureRecognizer { return true }
        var responder: UIResponder? = other.view
        while let current = responder {
            if let navigation = current as? UINavigationController {
                return other === navigation.interactivePopGestureRecognizer
                    || other === navigation.interactiveContentPopGestureRecognizer
            }
            responder = current.next
        }
        return false
    }

    /// Vertical scroll views may start alongside the pan; once the pan wins they are cancelled so
    /// the list does not drift while the card moves.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === pan && other.view is UIScrollView
    }

    private var simultaneousScrollPans: [UIGestureRecognizer] {
        var result: [UIGestureRecognizer] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView,
               scroll.panGestureRecognizer.state == .began || scroll.panGestureRecognizer.state == .changed {
                result.append(scroll.panGestureRecognizer)
            }
            view.subviews.forEach(walk)
        }
        walk(model.isOpen ? drawerController.view : contentController.view)
        return result
    }

    func cancelCompetingScrolls() {
        for recognizer in simultaneousScrollPans {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
    }

    private func touchIsInHorizontalScroller(_ point: CGPoint) -> Bool {
        var hit = view.hitTest(point, with: nil)
        while let current = hit, current !== view {
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
               scroll.contentSize.width > scroll.bounds.width + 1 {
                return true
            }
            hit = current.superview
        }
        return false
    }
}
