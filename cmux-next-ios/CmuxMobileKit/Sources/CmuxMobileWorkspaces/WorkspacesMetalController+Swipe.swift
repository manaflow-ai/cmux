#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import UIKit

private let theme = CmuxMobileTheme.standard

/// A row's trailing swipe actions in the Metal list: the owner's `UISwipeActionsConfiguration` (the same as the
/// UICollectionView list's: Close, Mark Read or Unread, Rename), drawn as UIKit buttons under the row's own image,
/// which slides left with the finger. As UIKit lays trailing actions out, the first (Close) is at the trailing edge.
/// The image is drawn again whenever the list lays the row out again (a status, a title, a badge), so an open row
/// stays live as a collection view's cell does. Trailing only: a rightward swipe from the leading edge belongs to the
/// team sidebar.
@MainActor
final class WorkspacesMetalSwipe {
    let id: String
    let configuration: UISwipeActionsConfiguration
    let container = UIView()
    let row = UIImageView()
    /// The row's layout the image shows: a new layout draws it again.
    var display: ListRowDisplay?
    /// The spinner turning in the image, at a working row's mark.
    var spinner: UIView?
    /// The actions, the trailing one (Close) first, as the configuration lists them.
    var buttons: [WorkspacesMetalSwipeAction] = []
    var offset: CGFloat = 0
    var openWidth: CGFloat { WorkspacesMetalSwipeAction.openWidth(buttons.count) }

    init(id: String, configuration: UISwipeActionsConfiguration) {
        self.id = id
        self.configuration = configuration
    }
}

extension WorkspacesMetalController {
    func installSwipe(on list: MetalListView) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
        pan.delegate = self
        // The drawer's pan waits for a row's pan by this name: a row whose actions are open takes the rightward
        // swipe to close them (Mail, and the UICollectionView list's rows).
        pan.name = RowSwipeActions.panName
        list.scrollView.addGestureRecognizer(pan)
    }

    /// Whether a pan is a swipe: mostly horizontal, leftward on a row (or either way on the row open now).
    func swipeShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard let list, !list.engine.isDragging else { return false }
        let velocity = pan.velocity(in: list)
        guard abs(velocity.x) > abs(velocity.y) * 1.2 else { return false }
        if swipe != nil { return true }
        guard velocity.x < 0, let row = list.engine.row(at: pan.location(in: list)), let item = items[row.id], case .row = item
        else { return false }
        return actions?.swipe(row.id, item).map { !$0.actions.isEmpty } == true
    }

    @objc func swiped(_ pan: UIPanGestureRecognizer) {
        guard let list else { return }
        switch pan.state {
        case .began:
            list.scrollView.panGestureRecognizer.isEnabled = false
            list.scrollView.panGestureRecognizer.isEnabled = true
            if swipe == nil, let row = list.engine.row(at: pan.location(in: list)) { openSwipe(row.id) }
            swipe.map { pan.setTranslation(CGPoint(x: $0.offset, y: 0), in: list) }
        case .changed:
            guard let swipe else { return }
            let x = min(0, pan.translation(in: list).x)
            let open = swipe.openWidth
            // Past the actions it follows at a third of the finger's pace, up to the row's width.
            let offset = x < -open ? -open + (x + open) / 3 : x
            setSwipeOffset(max(offset, -list.bounds.width), animated: false)
        case .ended:
            guard let swipe else { return }
            let velocity = pan.velocity(in: list).x
            let open = swipe.openWidth
            if swipe.configuration.performsFirstActionWithFullSwipe, -swipe.offset > list.bounds.width * 0.55,
               let first = swipe.configuration.actions.first, let button = swipe.buttons.first {
                setSwipeOffset(-list.bounds.width, animated: true)
                first.handler(first, button) { [weak self] _ in self?.closeSwipe(animated: true) }
            } else if velocity < -400 || (velocity <= 400 && -swipe.offset > open / 2) {
                setSwipeOffset(-open, animated: true)
            } else {
                closeSwipe(animated: true)
            }
        case .cancelled, .failed:
            closeSwipe(animated: true)
        default:
            break
        }
    }

    func openSwipe(_ id: String) {
        guard let list, let item = items[id], let configuration = actions?.swipe(id, item), !configuration.actions.isEmpty,
              let drawn = list.engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }),
              let image = list.surface.renderRow(id) else { return }
        clearPressFill()
        let swipe = WorkspacesMetalSwipe(id: id, configuration: configuration)
        let container = swipe.container
        container.clipsToBounds = true
        container.backgroundColor = theme.colors.bg.uiColor
        container.accessibilityIdentifier = "workspaces.swipe"
        let type = presenter.type(list.engine.appearance.contentSizeCategory)
        for action in configuration.actions {
            let button = WorkspacesMetalSwipeAction(action, font: type.footnote)
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self, let button else { return }
                action.handler(action, button) { [weak self] _ in self?.closeSwipe(animated: true) }
            }, for: .touchUpInside)
            swipe.buttons.append(button)
            container.addSubview(button)
        }
        swipe.row.backgroundColor = theme.colors.bg.uiColor
        paintSwipeRow(swipe, image, drawn.display)
        container.addSubview(swipe.row)
        list.scrollView.addSubview(container)
        self.swipe = swipe
        // Open, the row is the shell's to close: a rightward swipe closes it instead of opening the team sidebar, as
        // over the UICollectionView list (the scenes UI test at 0351d178 opened the sidebar over the open actions).
        RowSwipeActions.shared.setOpen(swipeOwner, close: { [weak self] in self?.closeSwipe(animated: true) })
        placeSwipe(drawn.frame)
    }

    /// This list's name among the shell's rows with open actions (`RowSwipeActions`).
    var swipeOwner: String { "workspaces.metal.\(ObjectIdentifier(self).hashValue)" }

    /// The open row's image and, where its mark is, a spinner (the row's image has none: the list's overlay turns it).
    private func paintSwipeRow(_ swipe: WorkspacesMetalSwipe, _ image: CGImage, _ display: ListRowDisplay) {
        guard let list else { return }
        swipe.display = display
        swipe.row.image = UIImage(cgImage: image, scale: list.surface.scale, orientation: .up)
        swipe.spinner?.removeFromSuperview()
        swipe.spinner = nil
        if let mark = WorkspacesMetalAnimations.mark(in: display) {
            let spinner = WorkspacesMetalAnimations.makeSpinner()
            let side = WorkspacesMetalAnimations.side
            spinner.frame = CGRect(x: mark.midX - side / 2, y: mark.midY - side / 2, width: side, height: side)
            swipe.row.addSubview(spinner)
            swipe.spinner = spinner
        }
    }

    func closeSwipe(animated: Bool) {
        guard let swipe else { return }
        self.swipe = nil
        RowSwipeActions.shared.setOpen(swipeOwner, close: nil)
        let done = { swipe.container.removeFromSuperview() }
        guard animated, !UIAccessibility.isReduceMotionEnabled else { return done() }
        swipe.offset = 0
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0, options: [.beginFromCurrentState]) {
            self.layoutSwipe(swipe)
        } completion: { _ in done() }
    }

    func setSwipeOffset(_ offset: CGFloat, animated: Bool) {
        guard let swipe else { return }
        swipe.offset = offset
        guard animated, !UIAccessibility.isReduceMotionEnabled else { return layoutSwipe(swipe) }
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0, options: [.beginFromCurrentState]) {
            self.layoutSwipe(swipe)
        }
    }

    /// The swiped row over its row as drawn this frame (a row that moves under it carries it).
    func swipeFrameDrawn(_ frame: ListFrame) {
        guard let swipe else { return }
        guard let drawn = frame.rows.first(where: { $0.id == swipe.id && $0.index != nil }) else {
            closeSwipe(animated: false)
            return
        }
        if drawn.display !== swipe.display, let image = list?.surface.renderRow(swipe.id) {
            paintSwipeRow(swipe, image, drawn.display)
        }
        placeSwipe(drawn.frame)
    }

    private func placeSwipe(_ rowFrame: CGRect) {
        guard let swipe, let list else { return }
        let content = rowFrame.offsetBy(dx: 0, dy: list.scrollView.contentOffset.y)
        if swipe.container.frame != content {
            swipe.container.frame = content
            layoutSwipe(swipe)
        }
    }

    /// The row at its offset and each action in its slot, centred on the row, the first at the trailing edge; an
    /// action shows once the row has slid past its slot's trailing edge (`WorkspacesMetalSwipeAction`).
    private func layoutSwipe(_ swipe: WorkspacesMetalSwipe, animated: Bool = true) {
        let bounds = swipe.container.bounds
        swipe.row.frame = CGRect(x: swipe.offset, y: 0, width: bounds.width, height: bounds.height)
        let room = -swipe.offset
        let width = WorkspacesMetalSwipeAction.capsule.width
        for (index, button) in swipe.buttons.enumerated() {
            let center = CGPoint(x: bounds.width - WorkspacesMetalSwipeAction.margin - width / 2
                                    - WorkspacesMetalSwipeAction.pitch * CGFloat(index),
                                 y: bounds.midY)
            let size = CGSize(width: width, height: button.groupHeight)
            if button.bounds.size != size { button.bounds = CGRect(origin: .zero, size: size) }
            button.center = center
            button.reveal(room >= WorkspacesMetalSwipeAction.threshold(index), animated: animated)
        }
    }

    private func clearPressFill() {
        list?.engine.setPressed(nil)
        list?.setNeedsRedraw()
    }
}
#endif
