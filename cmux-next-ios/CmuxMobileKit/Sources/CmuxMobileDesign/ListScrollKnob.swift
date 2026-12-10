#if os(iOS)
import UIKit

/// A list's scroll indicator drawn by the app, for a list that holds a window of its rows: where
/// the screen is in the whole list, and dragged to scroll the whole list. The Workspaces list's
/// (`WorkspacesIndicatorMode.app`) and the agent chat's (`ChatIndicatorMode.app`).
///
/// The system's indicator on a list as long as the rows it holds shows the place in those: it ran
/// its whole track every three pages of workspaces. This one is placed from where the list is
/// among all its rows (`ListPlaceGeometry`), which costs three counts and the length of the rows
/// held. No row is read or measured for it.
///
/// It is a subview of the list, placed after each layout pass as the system's is. It shows while
/// a finger moves the list and fades after. A finger held on it takes it: it follows the finger,
/// and the list goes to that place (`seek`, the list's owner). Inside the rows held that is an
/// offset. Outside them the list is asked for the rows there, and they show when they are in:
/// until then the rows on screen stay.
///
/// With VoiceOver on, the system's indicator stays: VoiceOver reads and adjusts that one (the
/// owner's `refreshMode`).
@MainActor
public final class ListScrollKnob: NSObject {
    private weak var list: UICollectionView?
    private let view = UIView()
    private let bar = UIView()
    /// The label beside the indicator while a finger holds it: made when a list gives `caption` and
    /// a finger first needs it, so a list with no label (the Workspaces list) adds nothing to itself.
    private var captionView: UIView?
    private var captionTitle: UILabel?
    private var captionDetail: UILabel?
    private var press: UILongPressGestureRecognizer?
    /// The strip of the list that takes a finger for the indicator while it shows (the list hit
    /// tests it first, in its own `hitTest`).
    public var touchView: UIView { view }

    /// Where the list is among all its rows, and sending it to a place among them (the list's
    /// owner).
    public var geometry: (() -> ListPlaceGeometry?)?
    public var seek: ((CGFloat) -> Void)?
    /// What the place under a finger holding the indicator is (a title and a detail line), shown
    /// beside it while the finger holds it: the chat names the turn. Nil result, or no closure:
    /// no label. A list that sets none (the Workspaces list) draws none.
    public var caption: ((CGFloat) -> (title: String, detail: String)?)?
    /// A finger took the indicator, and let it go.
    public var grabbed: (() -> Void)?
    public var released: (() -> Void)?

    /// The app draws the indicator.
    public private(set) var isOn = false
    private var isShown = false
    /// A fade is waiting for its moment (`fadeLater`); a new reason to stay on screen calls it off.
    private var fadeWaits = false
    /// A finger holds the indicator: where on it, and where its top is.
    fileprivate var drag: (grab: CGFloat, top: CGFloat)?
    public var isDragged: Bool { drag != nil }
    /// A finger at `point` (in the list's space) is the indicator's: it holds it, or it is on it
    /// while it shows.
    public func takes(_ point: CGPoint) -> Bool {
        isDragged || (isShown && view.isUserInteractionEnabled && view.frame.contains(point))
    }

    /// How wide the indicator is, at rest and under a finger, its gap to the list's edge, and the
    /// strip of the list around it that takes the finger.
    public static let width: CGFloat = 3
    public static let heldWidth: CGFloat = 7
    public static let edge: CGFloat = 3
    public static let reach = CGSize(width: 28, height: 10)
    /// How long it stays after the list rests, and how long it takes to go.
    public static let rest: TimeInterval = 0.8
    public static let fade: TimeInterval = 0.3
    /// How long a finger rests on it before it is taken (a tap or a swipe that starts there
    /// scrolls the list as anywhere else).
    public static let hold: TimeInterval = 0.15

    public func attach(to list: UICollectionView) {
        self.list = list
        view.isHidden = true
        view.alpha = 0
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        // Over the cells, whatever order the list adds them in.
        view.layer.zPosition = 1000
        bar.isUserInteractionEnabled = false
        // The system indicator's own tones, read off screenshots of it over the list's rows: 128 of
        // 255 on the dark rows' black, 166 on the light rows' white.
        bar.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.5) : UIColor(white: 0, alpha: 0.36) }
        view.addSubview(bar)
        list.addSubview(view)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = Self.hold
        press.delegate = self
        view.addGestureRecognizer(press)
        self.press = press
    }

    /// Whether the app draws the list's indicator, read with each model the list is given, so the
    /// setting and VoiceOver take effect with the list's next change. (The list's own indicator is
    /// shown or not by its owner.)
    public func refreshMode(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        if !on {
            drag = nil
            hide(animated: false)
            hideCaption()
        }
    }

    // MARK: Where it is

    /// What the track keeps from the list's bounds: its start from their top, and the indicator's
    /// side from theirs. Nil: the system indicator's own on a list that adds its safe area (the
    /// bars, then the list's indicator insets). A list that sets the whole of its indicator's
    /// insets by hand (`runVerticalIndicator`, the agent chat) gives those.
    public var edges: ((UIScrollView) -> (top: CGFloat, left: CGFloat, right: CGFloat))?

    private func trackEdges(_ list: UIScrollView) -> (top: CGFloat, left: CGFloat, right: CGFloat) {
        if let edges { return edges(list) }
        let safe = list.safeAreaInsets
        return (safe.top + list.verticalScrollIndicatorInsets.top, safe.left, safe.right)
    }

    /// Where the track starts, from the top of the list's bounds.
    private func trackStart(_ list: UIScrollView) -> CGFloat { trackEdges(list).top }

    /// After each layout pass of the list: the indicator at its place on screen, in the list's
    /// own (scrolling) space. Nothing while it is not shown.
    public func place() {
        guard isOn, isShown, let list, let geometry = geometry?() else { return }
        guard geometry.scrolls else { return hide(animated: false) }
        let length = geometry.bar.length
        let top = drag?.top ?? geometry.bar.top
        let edges = trackEdges(list), bounds = list.bounds
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - edges.right - Self.reach.width : bounds.minX + edges.left
        let frame = CGRect(x: x, y: bounds.minY + edges.top + top - Self.reach.height, width: Self.reach.width,
                           height: length + Self.reach.height * 2)
        if view.frame != frame { view.frame = frame }
        let wide = drag == nil ? Self.width : Self.heldWidth
        let barFrame = CGRect(x: leftToRight ? Self.reach.width - Self.edge - wide : Self.edge, y: Self.reach.height, width: wide, height: length)
        if bar.frame != barFrame {
            bar.frame = barFrame
            bar.layer.cornerRadius = wide / 2
        }
    }

    /// The indicator as it is drawn now, from the top of the list's bounds (the bench's readout);
    /// nil while it does not show.
    public var drawn: (y: CGFloat, length: CGFloat, alpha: CGFloat, width: CGFloat)? {
        guard isOn, isShown, let list else { return nil }
        return (view.frame.minY + bar.frame.minY - list.bounds.minY, bar.frame.height, view.alpha, bar.frame.width)
    }

    // MARK: Showing and going

    /// The list moved: shown while a finger moves it (or its coast).
    public func scrolled(byFinger: Bool) {
        guard isOn, byFinger else { return }
        show()
    }

    /// The list came to rest: the indicator goes a moment later.
    public func rested() {
        guard isOn, isShown, drag == nil else { return }
        fadeLater()
    }

    /// Shown for a moment (`flashScrollIndicators`). False: the app draws no indicator now.
    public func flash() -> Bool {
        guard isOn else { return false }
        show()
        fadeLater()
        return true
    }

    fileprivate func show() {
        stay()
        guard !isShown, geometry?()?.scrolls == true else { return }
        isShown = true
        view.isHidden = false
        view.isUserInteractionEnabled = true
        place()
        move(0.1) { self.view.alpha = 1 }
    }

    fileprivate func stay() {
        guard fadeWaits else { return }
        fadeWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeNow), object: nil)
    }

    fileprivate func fadeLater() {
        stay()
        fadeWaits = true
        perform(#selector(fadeNow), with: nil, afterDelay: Self.rest, inModes: [.common])
    }

    @objc private func fadeNow() {
        fadeWaits = false
        guard drag == nil else { return }
        hide(animated: true)
    }

    private func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        view.isUserInteractionEnabled = false
        guard animated else {
            view.alpha = 0
            view.isHidden = true
            return
        }
        move(Self.fade) { self.view.alpha = 0 } completion: { [weak self] _ in
            guard let self, !isShown else { return }
            view.isHidden = true
        }
    }

    // MARK: The label beside it

    /// The label for the place under the finger, beside the indicator and level with it, kept
    /// inside the list. It floats over the rows (no layout, no row moves for it).
    private func showCaption(at place: CGFloat) {
        guard let list, let text = caption?(place) else { return hideCaption() }
        let (view, title, detail) = captionParts(in: list)
        title.text = text.title
        detail.text = text.detail
        let maxWidth = max(120, min(280, list.bounds.width - 72))
        let inner = CGSize(width: maxWidth - 24, height: .greatestFiniteMagnitude)
        let titleSize = title.sizeThatFits(inner)
        let detailSize = text.detail.isEmpty ? .zero : detail.sizeThatFits(inner)
        let width = min(maxWidth, max(titleSize.width, detailSize.width) + 24)
        let height = titleSize.height + (detailSize.height > 0 ? detailSize.height + 2 : 0) + 16
        title.frame = CGRect(x: 12, y: 8, width: width - 24, height: titleSize.height)
        detail.frame = CGRect(x: 12, y: 8 + titleSize.height + 2, width: width - 24, height: detailSize.height)
        let edges = trackEdges(list)
        let top = list.bounds.minY + edges.top
        let level = self.view.frame.minY + bar.frame.midY - height / 2
        let y = min(max(level, top), max(top, list.bounds.maxY - height - 8))
        let x = self.view.frame.minX + bar.frame.minX - 10 - width
        UIView.performWithoutAnimation { view.frame = CGRect(x: x, y: y, width: width, height: height) }
        if view.isHidden {
            view.isHidden = false
            move(0.1) { view.alpha = 1 }
        }
    }

    private func hideCaption() {
        guard let captionView, !captionView.isHidden else { return }
        move(0.12) { captionView.alpha = 0 } completion: { [weak self] _ in
            guard let self, drag == nil else { return }
            captionView.isHidden = true
        }
    }

    private func captionParts(in list: UICollectionView) -> (UIView, UILabel, UILabel) {
        if let captionView, let captionTitle, let captionDetail { return (captionView, captionTitle, captionDetail) }
        let view = UIView(), title = UILabel(), detail = UILabel()
        view.isHidden = true
        view.alpha = 0
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.layer.zPosition = 1001
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.17, alpha: 0.96) : UIColor(white: 0.96, alpha: 0.96) }
        title.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12, weight: .semibold))
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .label
        detail.font = .preferredFont(forTextStyle: .caption2)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = .secondaryLabel
        view.addSubview(title)
        view.addSubview(detail)
        list.addSubview(view)
        (captionView, captionTitle, captionDetail) = (view, title, detail)
        return (view, title, detail)
    }

    // MARK: A finger on it

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard isOn, let list, let geometry = geometry?() else { return }
        // On the track: the finger in the list's space, less how far the list is scrolled.
        let y = press.location(in: list).y - list.bounds.minY - trackStart(list)
        switch press.state {
        case .began:
            let (top, length) = geometry.bar
            drag = (min(max(y - top, 0), length), top)
            stay()
            // A coast ends under the finger, as it does anywhere on the list.
            list.setContentOffset(list.contentOffset, animated: false)
            // The list's own drag runs beside the hold (`shouldRecognizeSimultaneouslyWith`); it
            // ends here, begun (a finger that caught the coast) or not, so the indicator alone
            // follows this finger.
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            grabbed?()
            move(0.15) { self.place() }
            showCaption(at: geometry.place)
        case .changed:
            guard let grab = drag?.grab else { return }
            let top = min(max(y - grab, ListPlaceGeometry.pad), ListPlaceGeometry.pad + geometry.travel)
            drag = (grab, top)
            let at = geometry.place(barTop: top)
            seek?(at)
            place()
            showCaption(at: at)
        case .ended, .cancelled, .failed:
            guard drag != nil else { return }
            drag = nil
            hideCaption()
            released?()
            move(0.15) { self.place() }
            fadeLater()
        default:
            break
        }
    }
}

#if DEBUG
extension ListScrollKnob {
    /// A bench's finger takes the indicator and puts it at `share` of its travel (0 the top, 1 the
    /// end), as `pressed` does for a finger held on it and moved there, with no touch.
    public func holdForBench(at share: CGFloat) {
        guard isOn, let geometry = geometry?(), geometry.scrolls else { return }
        let top = ListPlaceGeometry.pad + min(max(share, 0), 1) * geometry.travel
        show()
        drag = (0, top)
        stay()
        grabbed?()
        let at = geometry.place(barTop: top)
        seek?(at)
        place()
        // The label a finger on it would show (a list that gives none shows none), so the bench pays for it.
        showCaption(at: at)
    }

    /// That finger lifts.
    public func releaseForBench() {
        guard drag != nil else { return }
        drag = nil
        hideCaption()
        released?()
        place()
        fadeLater()
    }
}
#endif

extension ListScrollKnob: UIGestureRecognizerDelegate {
    /// A finger that lands on the indicator while the list coasts catches the list, and the list's
    /// drag begins at once; alone it would keep the hold from ever taking the indicator (the finger
    /// then scrolled the list, or the row under it opened its menu). The hold runs beside it, and
    /// ends it when it takes the indicator (`pressed`).
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === list?.panGestureRecognizer
    }

    /// A change of the indicator's own look, animated unless Reduce Motion is on (then it is made at once).
    private func move(_ seconds: TimeInterval, _ change: @escaping () -> Void, completion: ((Bool) -> Void)? = nil) {
        guard !UIAccessibility.isReduceMotionEnabled else {
            change()
            completion?(true)
            return
        }
        UIView.animate(withDuration: seconds, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: change, completion: completion)
    }
}
#endif
