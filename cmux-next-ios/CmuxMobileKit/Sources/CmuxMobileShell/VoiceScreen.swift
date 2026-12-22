#if os(iOS)
import CmuxMobileDesign
import UIKit

/// What is on screen, as UIKit has it, for voice's Back, sheets and scrolling. It works on every screen of the
/// app, one added later included.
@MainActor
struct VoiceScreen {
    /// The app's own window's root.
    let root: UIViewController

    init?() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let root = scene.windows.first(where: { $0.windowLevel == .normal && !$0.isHidden })?.rootViewController else { return nil }
        self.init(root: root)
    }

    init(root: UIViewController) {
        self.root = root
    }

    /// The controller over everything else: the last one presented.
    var top: UIViewController {
        var top = root
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    enum Cover { case none, sheet, question, draft }

    /// What is over the app: a sheet voice may put away, or a question only a finger answers (an alert, a
    /// dialog, a sheet that says it must be answered), or a page with words typed on it, which closing would lose.
    var cover: Cover {
        guard top !== root else { return .none }
        if top is UIAlertController || top.isModalInPresentation { return .question }
        return holdsWriting(top.view) ? .draft : .sheet
    }

    private func holdsWriting(_ view: UIView) -> Bool {
        guard !view.isHidden else { return false }
        if view is UISearchTextField { return false }
        if let field = view as? UITextField { return field.isEnabled && !(field.text ?? "").isEmpty }
        if let text = view as? UITextView, text.isEditable { return !text.text.isEmpty }
        return view.subviews.contains(where: holdsWriting)
    }

    /// Puts the top sheet away, as pulling it down does. Never a question.
    func dismissSheet() async -> Bool {
        let top = top
        guard cover == .sheet, let presenter = top.presentingViewController else { return false }
        await withCheckedContinuation { done in presenter.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { done.resume() } }
        // UIKit tells SwiftUI only of a person's own dismissal; its binding ends here as it does there.
        if let sheet = top.presentationController { sheet.delegate?.presentationControllerDidDismiss?(sheet) }
        return true
    }

    /// Goes back one page of the stack on screen. False on its first page.
    func pop() -> Bool {
        let stacks = descendants(of: top).compactMap { $0 as? UINavigationController }.filter { isShown($0.view) && $0.viewControllers.count > 1 }
        guard let stack = stacks.last else { return false }
        stack.popViewController(animated: !UIAccessibility.isReduceMotionEnabled)
        return true
    }

    /// Settings' stack is not among those whose pushes are waited for; what is on screen now is.
    func trackStacks() {
        for case let stack as UINavigationController in descendants(of: top) where isShown(stack.view) { NavigationTransitions.shared.track(stack) }
    }

    enum Scroll { case top, bottom, middle, up, down }

    enum Scrolled { case moved, atEnd, nothing }

    /// Scrolls the page's main list. `nothing`: no list on screen is taller than the screen.
    func scroll(_ scroll: Scroll) -> Scrolled {
        guard let view = mainScrollView else { return .nothing }
        let inset = view.adjustedContentInset
        let first = -inset.top
        let last = max(first, view.contentSize.height + inset.bottom - view.bounds.height)
        let page = max(80, (view.bounds.height - inset.top - inset.bottom) * 0.85)
        let now = view.contentOffset.y
        let target: CGFloat = switch scroll {
        case .top: first
        case .bottom: last
        case .middle: (first + last) / 2
        case .up: max(first, now - page)
        case .down: min(last, now + page)
        }
        guard abs(target - now) > 1 else { return .atEnd }
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: target), animated: !UIAccessibility.isReduceMotionEnabled)
        return .moved
    }

    /// The largest list on screen that has more than a screenful, sideways strips and text fields aside.
    var mainScrollView: UIScrollView? {
        guard let window = top.view.window else { return nil }
        var best: (view: UIScrollView, area: CGFloat)?
        var open: [UIView] = [top.view]
        while let view = open.popLast() {
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            open.append(contentsOf: view.subviews)
            guard let scroll = view as? UIScrollView, scroll.isScrollEnabled, !(scroll is UITextView) else { continue }
            let inset = scroll.adjustedContentInset
            guard scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height + 1 else { continue }
            let shown = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
            guard !shown.isNull else { continue }
            let area = shown.width * shown.height
            if area > (best?.area ?? 0) { best = (scroll, area) }
        }
        return best?.view
    }

    private func descendants(of controller: UIViewController) -> [UIViewController] {
        [controller] + controller.children.flatMap(descendants)
    }

    private func isShown(_ view: UIView) -> Bool {
        guard let window = view.window else { return false }
        var up: UIView? = view
        while let now = up {
            if now.isHidden || now.alpha < 0.01 { return false }
            up = now.superview
        }
        return view.convert(view.bounds, to: window).intersects(window.bounds)
    }
}
#endif
