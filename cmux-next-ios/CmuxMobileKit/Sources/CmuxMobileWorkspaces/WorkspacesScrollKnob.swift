#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import UIKit

/// Where the Workspaces list's scroll indicator goes: numbers only.
///
/// The list holds a window of pages (`WorkspacesListPages`), and the system's indicator shows the
/// place in the rows a list holds: it ran its whole track every three pages. This one shows the
/// place in the whole list, from three counts the list has anyway (the rows before the pages, in
/// them and after them) and the mean height of the rows held, which stands for the rows that are
/// not. No row is read or measured for it.
struct WorkspacesKnobGeometry: Equatable {
    /// Rows before the pages held, in them, and after them.
    var before = 0
    var held = 0
    var after = 0
    /// The length of the rows held (the list's content), of what shows of them between the bars,
    /// and of the stretch of the screen the indicator moves in.
    var content: CGFloat = 0
    var visible: CGFloat = 0
    var track: CGFloat = 0
    /// How far the list is scrolled into the rows held (0 at their top).
    var scrolled: CGFloat = 0

    /// The indicator's least length, and what it keeps clear at each end of its track: the
    /// system's own, read off its indicator's frame (iOS 27).
    static let shortest: CGFloat = 36
    static let pad: CGFloat = 3
    /// Its least length while the list is pulled past an end.
    static let squeezed: CGFloat = 8

    /// A row's mean height, headers and gaps shared out over the rows.
    var row: CGFloat { held > 0 ? content / CGFloat(held) : 0 }
    /// The length of the whole list, and how far it scrolls.
    var all: CGFloat { content + row * CGFloat(before + after) }
    var range: CGFloat { all - visible }
    /// There is something to scroll, and room to show where.
    var scrolls: Bool { visible > 0 && range > 0.5 && track > Self.shortest + Self.pad * 2 }

    /// The place in the whole list: 0 at its top, 1 at its end, past either while pulled past it.
    var place: CGFloat { range > 0 ? (row * CGFloat(before) + scrolled) / range : 0 }

    /// The indicator's length at rest, and how far its top can travel.
    var length: CGFloat { all > 0 ? max(Self.shortest, (track - Self.pad * 2) * visible / all) : Self.shortest }
    var travel: CGFloat { max(0, track - Self.pad * 2 - length) }

    /// The indicator, from the track's start. Pulled past an end it shortens against that end, as
    /// the system's does.
    var bar: (top: CGFloat, length: CGFloat) {
        let place = self.place
        let over = place < 0 ? -place * range : place > 1 ? (place - 1) * range : 0
        guard over > 0 else { return (Self.pad + place * travel, length) }
        let short = max(Self.squeezed, length - over)
        return (place < 0 ? Self.pad : track - Self.pad - short, short)
    }

    /// The place that puts the indicator's top at `top` (a finger holds it there).
    func place(barTop top: CGFloat) -> CGFloat {
        travel > 0 ? min(max((top - Self.pad) / travel, 0), 1) : 0
    }

    /// At `place`: the row of the whole list at the top of the screen, and how far into the rows
    /// held the list is scrolled then (outside them: before 0, or past their end).
    func rowAtTop(_ place: CGFloat) -> CGFloat { row > 0 ? place * range / row : 0 }
    func scrolled(at place: CGFloat) -> CGFloat { place * range - row * CGFloat(before) }
}

/// The Workspaces list's own scroll indicator (`devswitch.workspaces.knob`, `app`): drawn by the
/// app where the screen is in the whole list, and dragged to scroll the whole list.
///
/// It is a subview of the list, placed after each layout pass as the system's is. It shows while
/// a finger moves the list and fades after. A finger held on it takes it: it follows the finger,
/// and the list goes to that place. Inside the pages held that is an offset. Outside them the
/// list is asked for the pages there (`ask`, the way Reveal in List gets its page), and the rows
/// show when they are in (`applied`): until then the rows on screen stay. Nothing is blank at
/// any point: the list never scrolls to where it holds no row.
///
/// With VoiceOver on, the system's indicator stays: VoiceOver reads and adjusts that one.
@MainActor
final class WorkspacesScrollKnob: NSObject {
    private weak var list: UICollectionView?
    private let view = UIView()
    private let bar = UIView()
    private var press: UILongPressGestureRecognizer?
    /// The strip of the list that takes a finger for the indicator while it shows (the list hit
    /// tests it first: `WorkspacesCollectionView.hitTest`).
    var touchView: UIView { view }

    /// The rows before the pages held, in them and after them, and the pages (nil: every row).
    var rows = (before: 0, held: 0, after: 0)
    var pageWindow: Range<Int>?
    /// The page a row of the whole list is on, and a request for other pages (the list's owner).
    var pageOfRow: ((Int) -> Int)?
    var ask: ((Range<Int>) -> Void)?
    /// A finger took the indicator.
    var grabbed: (() -> Void)?

    /// The app draws the indicator (the switch, and no VoiceOver).
    private(set) var isOn = false
    private var isShown = false
    /// A fade is waiting for its moment (`fadeLater`); a new reason to stay on screen calls it off.
    private var fadeWaits = false
    /// A finger holds the indicator: where on it, and where its top is.
    private var drag: (grab: CGFloat, top: CGFloat)?
    /// A place whose pages are not held yet: the pages asked for, and since when.
    private var seeking: (place: CGFloat, asked: Range<Int>, since: CFTimeInterval)?
    var isSeeking: Bool { seeking != nil }
    var isDragged: Bool { drag != nil }
    /// A finger at `point` (in the list's space) is the indicator's: it holds it, or it is on it
    /// while it shows.
    func takes(_ point: CGPoint) -> Bool {
        isDragged || (isShown && view.isUserInteractionEnabled && view.frame.contains(point))
    }

    /// Places that needed other pages, and the longest any waited for them, in milliseconds (tests,
    /// the bench).
    private(set) var seekCount = 0
    private(set) var seekLongestMs: Double = 0

    /// How wide the indicator is, at rest and under a finger, its gap to the list's edge, and the
    /// strip of the list around it that takes the finger.
    static let width: CGFloat = 3
    static let heldWidth: CGFloat = 7
    static let edge: CGFloat = 3
    static let reach = CGSize(width: 28, height: 10)
    /// How long it stays after the list rests, and how long it takes to go.
    static let rest: TimeInterval = 0.8
    static let fade: TimeInterval = 0.3
    /// How long a finger rests on it before it is taken (a tap or a swipe that starts there
    /// scrolls the list as anywhere else).
    static let hold: TimeInterval = 0.15
    /// Rows kept between the screen and an end of the pages held that is not the list's end: a
    /// place nearer than this gets its own pages.
    static let margin: CGFloat = 30

    /// Another indicator sends the list to places through this one (`WorkspacesIndicatorProxy`):
    /// `seek` works though the app draws nothing.
    private(set) var seeksForProxy = false

    /// Where the bar is drawn in the list's content, how long, and how opaque (the stress bench).
    var drawn: (y: CGFloat, length: CGFloat, alpha: CGFloat)? {
        guard isOn, isShown else { return nil }
        return (view.frame.minY + bar.frame.minY, bar.frame.height, view.alpha)
    }

    func attach(to list: UICollectionView) {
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
        refreshMode()
    }

    /// Whose indicator the list shows: this one, or the system's. Read with each model the list
    /// is given, so the switch and VoiceOver take effect with the list's next change.
    func refreshMode() {
        guard let list else { return }
        let mode = WorkspacesIndicatorMode.current
        let on = mode == .app
        // The list's own indicator shows unless the app's or the proxy's stands in for it.
        let own = mode == .length || mode == .system
        guard on != isOn || seeksForProxy != (mode == .proxy) || list.showsVerticalScrollIndicator != own else { return }
        isOn = on
        seeksForProxy = mode == .proxy
        list.showsVerticalScrollIndicator = own
        if !on {
            drag = nil
            if !seeksForProxy { seeking = nil }
            hide(animated: false)
        }
    }

    // MARK: Where it is

    func geometry() -> WorkspacesKnobGeometry? {
        guard let list, list.bounds.height > 0 else { return nil }
        let insets = list.adjustedContentInset, safe = list.safeAreaInsets
        var geometry = WorkspacesKnobGeometry()
        // With no row of a workspace held, the content is all there is to place.
        if rows.held > 0 { (geometry.before, geometry.held, geometry.after) = rows }
        geometry.content = list.contentSize.height
        geometry.visible = list.bounds.height - insets.top - insets.bottom
        // The system indicator's own track: between the bars, less the list's indicator insets (the
        // room for what floats over its bottom, and the connection banner's over its top).
        geometry.track = list.bounds.height - safe.top - safe.bottom - list.verticalScrollIndicatorInsets.top - list.verticalScrollIndicatorInsets.bottom
        geometry.scrolled = list.contentOffset.y + insets.top
        return geometry
    }

    /// Where the track starts, from the top of the list's bounds.
    private func trackStart(_ list: UIScrollView) -> CGFloat { list.safeAreaInsets.top + list.verticalScrollIndicatorInsets.top }

    /// After each layout pass of the list: the indicator at its place on screen, in the list's
    /// own (scrolling) space. Nothing while it is not shown.
    func place() {
        guard isOn, isShown, let list, let geometry = geometry() else { return }
        guard geometry.scrolls else { return hide(animated: false) }
        let length = geometry.bar.length
        let top = drag?.top ?? geometry.bar.top
        let safe = list.safeAreaInsets, bounds = list.bounds
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - safe.right - Self.reach.width : bounds.minX + safe.left
        let frame = CGRect(x: x, y: bounds.minY + trackStart(list) + top - Self.reach.height, width: Self.reach.width,
                           height: length + Self.reach.height * 2)
        if view.frame != frame { view.frame = frame }
        let wide = drag == nil ? Self.width : Self.heldWidth
        let barFrame = CGRect(x: leftToRight ? Self.reach.width - Self.edge - wide : Self.edge, y: Self.reach.height, width: wide, height: length)
        if bar.frame != barFrame {
            bar.frame = barFrame
            bar.layer.cornerRadius = wide / 2
        }
    }

    // MARK: Showing and going

    /// The list moved: shown while a finger moves it (or its coast).
    func scrolled(byFinger: Bool) {
        guard isOn, byFinger else { return }
        show()
    }

    /// The list came to rest: the indicator goes a moment later.
    func rested() {
        guard isOn, isShown, drag == nil else { return }
        fadeLater()
    }

    /// Shown for a moment (`flashScrollIndicators`). False: the system's indicator is in use.
    func flash() -> Bool {
        guard isOn else { return false }
        show()
        fadeLater()
        return true
    }

    private func show() {
        stay()
        guard !isShown, geometry()?.scrolls == true else { return }
        isShown = true
        view.isHidden = false
        view.isUserInteractionEnabled = true
        place()
        UIView.animate(withDuration: 0.1, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.view.alpha = 1 }
    }

    private func stay() {
        guard fadeWaits else { return }
        fadeWaits = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeNow), object: nil)
    }

    private func fadeLater() {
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
        UIView.animate(withDuration: Self.fade, delay: 0, options: [.beginFromCurrentState]) { self.view.alpha = 0 } completion: { [weak self] _ in
            guard let self, !isShown else { return }
            view.isHidden = true
        }
    }

    // MARK: A finger on it

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard isOn, let list, let geometry = geometry() else { return }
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
            UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState]) { self.place() }
        case .changed:
            guard let grab = drag?.grab else { return }
            let top = min(max(y - grab, WorkspacesKnobGeometry.pad), WorkspacesKnobGeometry.pad + geometry.travel)
            drag = (grab, top)
            seek(geometry.place(barTop: top))
            place()
        case .ended, .cancelled, .failed:
            guard drag != nil else { return }
            drag = nil
            UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState]) { self.place() }
            fadeLater()
        default:
            break
        }
    }

    /// A finger began to scroll the list itself: a place still waiting for its pages is dropped.
    func listDragged() {
        seeking = nil
    }

    // MARK: Going to a place

    /// Shows the list at `place` of the whole list (0 its top, 1 its end). Inside the pages held,
    /// at once. Outside them the pages there are asked for, and the list goes there when they
    /// are in (`applied`); the rows on screen stay until then.
    func seek(_ place: CGFloat) {
        guard isOn || seeksForProxy, let geometry = geometry(), geometry.scrolls else { return }
        let place = min(max(place, 0), 1)
        let top = geometry.rowAtTop(place)
        let screen = geometry.row > 0 ? geometry.visible / geometry.row : 0
        // The rows held reach `margin` past the screen there, or end where the list does.
        let lower = CGFloat(geometry.before) + (geometry.before > 0 ? Self.margin : 0)
        let upper = CGFloat(geometry.before + geometry.held) - (geometry.after > 0 ? Self.margin : 0)
        guard let pageWindow, let ask, top < lower - 0.5 || top + screen > upper + 0.5 else { return land(place, geometry) }
        let page = max(0, pageOfRow?(Int(top)) ?? Int(top) / WorkspacesListPages.size)
        let wanted = max(0, page - 1)..<(page + 2)
        // These are the pages already: the rows are as near as the list has them.
        guard wanted != pageWindow else { return land(place, geometry) }
        let now = CACurrentMediaTime()
        if seeking == nil { seekCount += 1 }
        let since = seeking?.since ?? now
        let asked = seeking?.asked
        seeking = (place, wanted, since)
        if asked != wanted { ask(wanted) }
    }

    /// The list applied rows: a place that waited for its pages shows now, or asks again when
    /// the pages that came are not the ones it needs (the finger moved on).
    func applied() {
        guard let waiting = seeking else { return }
        list?.layoutIfNeeded()
        seek(waiting.place)
    }

    private func land(_ place: CGFloat, _ geometry: WorkspacesKnobGeometry) {
        guard let list else { return }
        if let waiting = seeking {
            seeking = nil
            let ms = (CACurrentMediaTime() - waiting.since) * 1000
            seekLongestMs = max(seekLongestMs, ms)
            #if DEBUG
            ListApplyProbe.shared.onSeek?("workspaces", ms)
            #endif
        }
        let lowest = -list.adjustedContentInset.top
        let highest = max(lowest, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
        let y = min(max(geometry.scrolled(at: place) + lowest, lowest), highest)
        // A plain offset: no scroll animation, and no end callbacks of one.
        if abs(y - list.contentOffset.y) > 0.25 { list.contentOffset.y = y }
    }
}

extension WorkspacesScrollKnob: UIGestureRecognizerDelegate {
    /// A finger that lands on the indicator while the list coasts catches the list, and the list's
    /// drag begins at once; alone it would keep the hold from ever taking the indicator (the finger
    /// then scrolled the list, or the row under it opened its menu). The hold runs beside it, and
    /// ends it when it takes the indicator (`pressed`).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === list?.panGestureRecognizer
    }
}
#endif
