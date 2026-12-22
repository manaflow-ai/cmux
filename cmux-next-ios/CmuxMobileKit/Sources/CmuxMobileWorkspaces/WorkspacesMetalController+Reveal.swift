#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileDesign
import UIKit

private let theme = CmuxMobileTheme.standard

/// The owner's scrolls on the Metal list, as the UICollectionView list's (`WorkspacesListController.scrollTo`,
/// `reveal`): a `theme.motion.smooth` scroll (the engine's `motion.scroll`) whose completion runs when it ends, and
/// Reveal Workspace in List's press fill over the row, held 0.4 s then faded over 1.2 s, with VoiceOver moved to it.
extension WorkspacesMetalController {
    func scrollTo(_ itemID: String, atTop: Bool, animated: Bool, completion: (() -> Void)?) {
        guard let list, list.engine.index(of: itemID) != nil else { completion?(); return }
        list.scrollToRow(itemID, position: atTop ? .top : .bottom, animated: animated && !UIAccessibility.isReduceMotionEnabled)
        afterScroll(completion)
    }

    /// Reveal Workspace in List: the row in the middle, then a press fill that fades on it.
    func reveal(_ itemID: String) {
        guard let list, list.engine.index(of: itemID) != nil else { return }
        list.scrollToRow(itemID, position: .center, animated: !UIAccessibility.isReduceMotionEnabled)
        afterScroll { [weak self] in self?.flashRevealed(itemID) }
    }

    /// Runs `done` when the list's own scroll ends (at once when none runs): the popover a scroll makes room for is
    /// placed at the row's new place, not its old one.
    func afterScroll(_ done: (() -> Void)?) {
        guard let done else { return }
        guard let list, list.engine.scroller.isAnimating else {
            list.map { _ = $0.engine.frame(at: max($0.engine.now, CACurrentMediaTime())) }
            return done()
        }
        scrollCompletions.append(done)
    }

    /// Each frame: the completions whose scroll has ended.
    func runScrollCompletions() {
        guard !scrollCompletions.isEmpty, let list, !list.engine.scroller.isAnimating else { return }
        let completions = scrollCompletions
        scrollCompletions = []
        completions.forEach { $0() }
    }

    /// The press fill over the revealed row's cell (its room less the space above it), on the drawing like the
    /// collection view's fill on the cell; kept under Reduce Motion (a fade, not motion).
    func flashRevealed(_ id: String) {
        guard let list, let row = list.engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return }
        let spacing = CGFloat(row.row?.content(as: WorkspacesMetalContent.self)?.spacingAbove ?? 0)
        var frame = row.frame.offsetBy(dx: 0, dy: list.scrollView.contentOffset.y)
        frame.origin.y += spacing
        frame.size.height -= spacing
        let fill = UIView(frame: frame)
        fill.backgroundColor = theme.colors.fillPressed.uiColor
        fill.isUserInteractionEnabled = false
        fill.accessibilityElementsHidden = true
        fill.accessibilityIdentifier = "workspaces.revealed"
        list.scrollView.addSubview(fill)
        revealedFill = fill
        UIView.animate(withDuration: 1.2, delay: 0.4, options: [.curveEaseOut], animations: { fill.alpha = 0 }) { _ in
            fill.removeFromSuperview()
        }
        UIAccessibility.post(notification: .layoutChanged, argument: list.accessibilityElement(forRow: id))
    }
}
#endif
