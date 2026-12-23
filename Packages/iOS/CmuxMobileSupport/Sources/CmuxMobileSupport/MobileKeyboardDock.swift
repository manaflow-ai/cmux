#if canImport(UIKit)
public import UIKit

/// Where a bottom composer docks: a layout guide whose top edge is the docked
/// software keyboard's top edge in its view, or the view's resting line when
/// no docked keyboard covers the view's bottom edge.
///
/// Pin a composer to ``guide`` instead of `view.keyboardLayoutGuide`. The
/// keyboard's notified frame places it, applied inside the keyboard's own
/// animation, so shows and hides ride the keyboard's curve. During an
/// interactive dismissal the finger places it, frame by frame.
///
/// The system guide alone is not enough on iOS 27.0 (simulator 24A434): with a
/// hardware keyboard attached it can read a full-width keyboard at the bottom
/// as undocked and sit at the bottom edge, so a composer pinned to it stayed
/// under the keyboard (Chief on its first show; the terminal after a rotation,
/// with no keyboard notification at all; verify/keyboard-pin.md).
///
/// A drag does not use it either. UIKit puts the keyboard's top edge at the
/// finger plus the guide's `keyboardDismissPadding` once the finger is below the
/// keyboard's docked top edge, and the dock computes the same place itself. As
/// the finger lets go, UIKit drops its own guide to the bottom inside the hide's
/// animation (0.011 s measured on iOS 27.2) before any handler here runs: a
/// composer on that guide was laid out at its resting place already, 185 pt in
/// one frame, and ``MobileKeyboardRelease`` had nothing left to ease.
///
/// The keyboard is measured against the view's frame in its window, and the
/// view can move there with no layout pass of its own: a transform on an
/// ancestor (iOS 26.5 shrinks a sheet back while another sheet covers it, and
/// the keyboard's show notification can come before that shrink is undone).
/// For a while after each keyboard notification the dock watches the view's
/// frame in its window once per display frame and re-reads the keyboard when
/// it moves (``watchSettling(keyboardAnimation:curve:)``). While an ancestor's
/// transform still holds the view off its own place (the covering sheet has
/// not gone yet), it keeps watching at a low frame rate until the view is back.
///
/// Only a keyboard that reaches the view's bottom edge counts
/// (``MobileKeyboardReservation``): a floating or split keyboard leaves the
/// composer at rest.
@MainActor
public final class MobileKeyboardDock: NSObject {
    /// Top: the docked keyboard's top edge, or the resting line. Bottom: the
    /// view's bottom edge. Full width.
    public let guide = UILayoutGuide()
    /// ``guide``'s `identifier`, for tools that look for it in a view.
    public static let guideIdentifier = "MobileKeyboardDock"

    /// The keyboard's notifications, as recorded app-wide (inject the app's
    /// tracker so a dock made while the keyboard is up starts on it); this
    /// dock reads its frames through `keyboardFrame(notified:)` in its window.
    private let keyboard: MobileKeyboardFrameTracker

    private weak var view: UIView?
    private let usesBottomSafeArea: Bool
    /// `guide.top == view.bottom + constant`: the notified keyboard, or where
    /// a drag has it or left it.
    private let notifiedTop: NSLayoutConstraint
    /// A drag moved the keyboard and let go; UIKit's notification for where
    /// the keyboard goes next has not come yet.
    private var holdingAfterDrag = false
    /// A drag over a shown keyboard: the finger places the guide.
    private var fingerDrag = false
    /// The gesture under way took the keyboard (`panned`): a keyboard notification in the middle of it ends
    /// `fingerDrag`, and the next step takes the keyboard up again if it is still shown.
    private var dragTook = false
    /// The guide's top as the drag began: a keyboard called back up never carries the guide above it.
    private var dragDockedTop: CGFloat = 0
    /// Display frames from a drag's lift until UIKit says where the keyboard goes (``releaseTick()``).
    private var releaseLink: CADisplayLink?
    /// Where the keyboard was drawn on the first of those frames.
    private var releaseFrom: CGFloat?
    private var releaseLast: CGFloat = 0
    /// When the keyboard was last seen moving after a let-go (`releaseTick`).
    private var releaseMovedAt: CFTimeInterval = 0
    /// A keyboard that stands still this long after a let-go, with no notification, stays where it is.
    static let releaseWait: CFTimeInterval = 0.5
    /// For a view whose composer another framework draws (a tab screen's SwiftUI row over a chat page): how
    /// far above the view's bottom edge that composer rests with no keyboard. Set, a keyboard sent away by a
    /// drag takes the guide down one display frame at a time, each step announced (``Dismissal/pulled(_:)``),
    /// so both are placed from one value. UIKit's animation and SwiftUI's start on their own clocks: UIKit
    /// held the main thread 80 ms in the hide, and the messages were 160 pt under a composer not yet moving.
    public var settlesByFrameTo: (@MainActor () -> CGFloat)?
    /// The way down under way: its display frames, from where, and how much of it (s) has been drawn.
    private var leaveLink: CADisplayLink?
    private var leaveFrom: CGFloat = 0
    private var leaveDrawn: CFTimeInterval = 0
    private var leaveLast: CFTimeInterval = 0
    /// The most one drawn frame may take the way down on (s): after a stall it goes on from where it was
    /// seen, instead of making the stall up in one step.
    static let leaveStep: CFTimeInterval = 1.0 / 30
    /// Display frames that compare the view's frame in its window with
    /// ``settleFrame`` until ``settleUntil``.
    private var settleLink: CADisplayLink?
    private var settleUntil: CFTimeInterval = 0
    /// The view's frame in its window when the dock last measured the keyboard.
    private var settleFrame: CGRect?
    /// When the keyboard's current animation ends, and its curve.
    private var keyboardAnimationEnd: CFTimeInterval = 0
    private var keyboardCurve = UIView.AnimationCurve(rawValue: 7) ?? .easeInOut
    /// A pop that carries this view's screen away carries the keyboard with it and posts it hiding:
    /// the guide stays where it is through it (``MobileKeyboardPopHold``).
    private let popHold: MobileKeyboardPopHold
    /// Runs when a pop's hold ends with no keyboard frame of its own to follow (the pop finished, or
    /// the keyboard did not come back after a cancelled one), after the guide re-read the keyboard.
    public var onPopHoldReleased: (() -> Void)?
    /// How long after a keyboard notification's animation the dock keeps
    /// watching: a sheet that covered the view finishes going in about 0.5 s.
    static let settleWindow: CFTimeInterval = 1.5

    /// What a finger does to the docked keyboard over a dock's view, for a view outside that view that
    /// sits on the same keyboard (a tab screen's bottom row over a chat page).
    public enum Dismissal: Sendable {
        /// A drag over the shown keyboard began.
        case began
        /// The keyboard's top edge is this far (pt) below its docked place, under the finger.
        case pulled(CGFloat)
        /// The keyboard goes on by itself, in the animation this runs in (``MobileKeyboardRelease``),
        /// to its docked place (`shown`) or away.
        case ended(shown: Bool)
    }

    /// Posted with every interactive dismissal a dock follows, in the notification center its tracker hears
    /// the keyboard in, at once (so also inside the animation of ``Dismissal/ended(shown:)``).
    public nonisolated static let dismissalNotification = Notification.Name("MobileKeyboardDock.dismissal")
    private nonisolated static let dismissalKey = "dismissal", windowKey = "window"

    /// What a ``dismissalNotification`` says: the dock, the window the dismissal is in, and the dismissal.
    public nonisolated static func dismissal(in notification: Notification) -> (dock: MobileKeyboardDock, window: UIWindow, dismissal: Dismissal)? {
        guard let dock = notification.object as? MobileKeyboardDock,
              let window = notification.userInfo?[windowKey] as? UIWindow,
              let dismissal = notification.userInfo?[dismissalKey] as? Dismissal else { return nil }
        return (dock, window, dismissal)
    }

    /// A dismissal was announced (`began`) and has not ended.
    private var announced = false
    /// The window it began in: its end is for that window, also once the view has left it.
    private weak var announcedWindow: UIWindow?

    private func announce(_ dismissal: Dismissal) {
        switch dismissal {
        case .began:
            announced = true
            announcedWindow = view?.window
        case .pulled: guard announced else { return }
        case .ended:
            guard announced else { return }
            announced = false
        }
        guard let announcedWindow else { return }
        keyboard.notificationCenter.post(name: Self.dismissalNotification, object: self,
                                         userInfo: [Self.windowKey: announcedWindow, Self.dismissalKey: dismissal])
    }

    /// - Parameters:
    ///   - view: the view the composer lives in.
    ///   - usesBottomSafeArea: rest on the bottom safe-area edge (as
    ///     `UIKeyboardLayoutGuide.usesBottomSafeArea`), else on the view's bottom.
    ///   - keyboard: the app's keyboard tracker.
    public init(view: UIView, usesBottomSafeArea: Bool, keyboard: MobileKeyboardFrameTracker) {
        self.view = view
        self.keyboard = keyboard
        self.usesBottomSafeArea = usesBottomSafeArea
        let system = view.keyboardLayoutGuide
        system.followsUndockedKeyboard = false
        system.usesBottomSafeArea = usesBottomSafeArea
        guide.identifier = Self.guideIdentifier
        view.addLayoutGuide(guide)
        notifiedTop = guide.topAnchor.constraint(equalTo: view.bottomAnchor)
        popHold = MobileKeyboardPopHold(view: view)
        super.init()
        popHold.onRelease = { [weak self] in self?.popHoldReleased() }
        NSLayoutConstraint.activate([
            guide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            guide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            guide.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            notifiedTop,
        ])
        notifiedTop.constant = notifiedConstant
        keyboard.subscribe(self) { [weak self] end, change in
            guard let self, !self.popHold.holds(keyboardEnd: end) else { return }
            switch change {
            case .willChangeFrame: self.follow()
            case .didChangeFrame: self.keyboardDidChangeFrame()
            }
        }
    }

    /// Whether a view parked off the window's side (the tab page a swipe brings in) docks as if it were
    /// on screen, so it arrives on the keyboard. Off: it has no keyboard until it is on screen.
    public var docksBesideTheScreen = false

    /// Whether a pop carrying this view's screen away holds the guide where it was
    /// (``MobileKeyboardPopHold``): a host that reads the keyboard's show and hide notifications
    /// itself ignores them meanwhile, as the dock does.
    public var isHoldingForPop: Bool { popHold.isHolding }

    /// A finger has the keyboard, or let go of it and UIKit has not said yet where it goes: the guide is
    /// at or below the docked keyboard's place. Its next layout after that reads false.
    public var isPulled: Bool { fingerDrag || holdingAfterDrag || leaveLink != nil }

    /// The hold ended with no keyboard frame to follow: on the keyboard as it is now.
    private func popHoldReleased() {
        // A drag the pop took over: its let-go posts nothing more.
        if holdingAfterDrag {
            holdingAfterDrag = false
            stopReleaseWatch()
            announce(.ended(shown: keyboard.isShown))
        }
        refresh()
        if let view, view.window != nil {
            // motion: allow a short ease onto a keyboard that did not come back after a cancelled back swipe (Reduce Motion lays it out at once).
            if UIAccessibility.isReduceMotionEnabled {
                view.layoutIfNeeded()
            } else {
                UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                    view.layoutIfNeeded()
                }
            }
        }
        onPopHoldReleased?()
    }

    /// Follows the keyboard through `scrollView`'s interactive dismissals
    /// (`keyboardDismissMode = .interactive`).
    public func trackInteractiveDismissal(of scrollView: UIScrollView) {
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
    }

    /// Re-reads the notified keyboard against the view's current frame and
    /// safe area (the view moved, resized or rotated while the keyboard
    /// stayed). Call it from the view's layout pass.
    public func refresh() {
        guard leaveLink == nil, !holdingAfterDrag, !fingerDrag, !popHold.isHolding else { return }
        let constant = notifiedConstant
        if notifiedTop.constant != constant { notifiedTop.constant = constant }
    }

    /// `guide.top - view.bottom` for the notified keyboard: the keyboard's
    /// overlap of the view's bottom edge, at least the resting line's.
    private var notifiedConstant: CGFloat {
        guard view != nil else { return 0 }
        let covered = keyboard.lastEndFrame.map { overlap(of: keyboardFrame(notified: $0)) } ?? 0
        return -max(covered, restInset)
    }

    /// The resting line's distance above the view's bottom edge.
    private var restInset: CGFloat {
        guard let view, usesBottomSafeArea else { return 0 }
        return view.safeAreaInsets.bottom
    }

    /// How far a keyboard at `screenFrame` (this app's screen coordinates)
    /// covers the view from its bottom edge.
    private func overlap(of screenFrame: CGRect) -> CGFloat {
        guard let view, let window = view.window else { return 0 }
        var frame = view.convert(view.bounds, to: window)
        if docksBesideTheScreen, frame.maxX <= window.bounds.minX + 0.5 || frame.minX >= window.bounds.maxX - 0.5 {
            frame.origin.x = window.bounds.minX
        }
        return MobileKeyboardReservation(
            keyboardFrameInWindow: window.convert(screenFrame, from: nil),
            viewFrameInWindow: frame
        ).height
    }

    /// A keyboard notification's frame in this app's screen coordinates, for
    /// anything in this dock's window that reads keyboard notifications.
    ///
    /// An iPhone app on an iPad (iOS 27.0 simulator) sees a 375 x 667 screen
    /// while the iPad's own keyboard spans the iPad's screen, and the
    /// notifications carry that keyboard in iPad points: `0, 881, 820 x 299`
    /// on an 820 x 1180 iPad, whose bottom edge is the iPad screen's. The
    /// app's window fills the iPad's height (scaled 1180 / 667), so the
    /// keyboard's top in the app is 881 x 667 / 1180 = 498 pt, where the
    /// system guide and the screen put it. A frame wider than the app's
    /// screen is scaled that way, shown or hidden as `showing` says (default:
    /// the tracker's reading of the latest frame; a hidden frame starts at the
    /// iPad's bottom). A shown frame in iPad points that is not full width (a
    /// floating or split iPad keyboard) docks nothing: `.zero`.
    public func keyboardFrame(notified end: CGRect, showing: Bool? = nil) -> CGRect {
        guard let screen = view?.window?.screen.bounds, end.maxY > 0 else { return end }
        if end.width > screen.width + 1 {
            let height = end.height * screen.height / end.maxY
            let top = showing ?? keyboard.isShown ? screen.maxY - height : screen.maxY
            return CGRect(x: screen.minX, y: top, width: screen.width, height: height)
        }
        // On screen, yet reaching below this screen's bottom: iPad points.
        if end.minY < screen.maxY - 0.5, end.maxY > screen.maxY + 1 { return .zero }
        return end
    }

    private func follow() {
        // UIKit posts the hide more than once: the way down goes on. A keyboard that shows again takes over.
        if leaveLink != nil {
            guard keyboard.isShown else { return }
            stopLeaving()
        } else if leaves() {
            return
        }
        // UIKit has decided where the keyboard goes: any drag hand-off ends,
        // also for a view out of its window (its next layout re-reads it).
        holdingAfterDrag = false
        fingerDrag = false
        stopReleaseWatch()
        announce(.ended(shown: keyboard.isShown))
        guard let view, view.window != nil else { return }
        // UIKit posts these inside the keyboard's animation; a nested animation
        // inherits its remaining duration and curve, so the composer rides it.
        var remaining = UIView.inheritedAnimationDuration
        // The keyboard's own curve (7), unless a cut transition lends its own.
        var curve = UIView.AnimationCurve(rawValue: 7) ?? .easeInOut
        var options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        if remaining <= 0, let cut = keyboard.interruptedAnimation, !UIAccessibility.isReduceMotionEnabled {
            // A transition that reverses a moving keyboard with no animation of
            // its own: carry the stack on from where it is drawn over the cut
            // transition's duration and curve, instead of one frame.
            remaining = cut.duration
            curve = cut.curve
            options.insert(UIView.AnimationOptions(rawValue: UInt(cut.curve.rawValue) << 16))
        }
        watchSettling(keyboardAnimation: remaining, curve: curve)
        let constant = notifiedConstant
        guard notifiedTop.constant != constant else { return }
        notifiedTop.constant = constant
        view.setNeedsLayout()
        guard remaining > 0 else {
            view.layoutIfNeeded()
            return
        }
        if UIView.inheritedAnimationDuration > 0 {
            // In the keyboard's animation: its curve, or a short ease when UIKit sends the keyboard off in
            // a few frames after a let-go (`MobileKeyboardRelease`).
            MobileKeyboardRelease.ride { view.layoutIfNeeded() }
            return
        }
        // Interruptible: without `.allowUserInteraction` UIKit drops every
        // touch on the views this pass moves until the keyboard settles, so a
        // keyboard key tap followed by a terminal tap waited instead of
        // reversing the keyboard mid-flight. `.beginFromCurrentState` makes the
        // reversal start from where the stack is on screen.
        // motion: allow inherits the system keyboard's own animation (or, for a reversal UIKit posts unanimated, the cut one's; Reduce Motion lays it out at once).
        UIView.animate(withDuration: remaining, delay: 0, options: options) {
            view.layoutIfNeeded()
        }
    }

    /// Starts the way down of ``settlesByFrameTo`` for a keyboard a drag sent away; whether it did.
    private func leaves() -> Bool {
        guard settlesByFrameTo != nil, announced, !keyboard.isShown, let view, view.window != nil,
              !UIAccessibility.isReduceMotionEnabled else { return false }
        holdingAfterDrag = false
        fingerDrag = false
        stopReleaseWatch()
        leaveFrom = notifiedTop.constant
        leaveDrawn = 0
        leaveLast = CACurrentMediaTime()
        let link = CADisplayLink(target: LinkTarget { [weak self] in self?.leaveTick() }, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        leaveLink = link
        return true
    }

    private func stopLeaving() {
        leaveLink?.invalidate()
        leaveLink = nil
    }

    /// One display frame of the way down: an ease-out over ``MobileKeyboardRelease/minimumRide``.
    private func leaveTick() {
        guard let view, let rest = settlesByFrameTo?(), view.window != nil else { return landed() }
        let now = CACurrentMediaTime()
        leaveDrawn += min(now - leaveLast, Self.leaveStep)
        leaveLast = now
        let left = max(0, 1 - leaveDrawn / MobileKeyboardRelease.minimumRide)
        guard left > 0 else { return landed() }
        // From below the resting place (a drag to the very bottom) there is nothing left to go.
        let end = max(leaveFrom, -rest)
        notifiedTop.constant = end + (leaveFrom - end) * left * left
        announce(.pulled(notifiedTop.constant + view.bounds.maxY - dragDockedTop))
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    private func landed() {
        stopLeaving()
        refresh()
        view?.setNeedsLayout()
        announce(.ended(shown: keyboard.isShown))
        guard let view, view.window != nil else { return }
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    /// Watches the view's frame in its window for ``settleWindow`` past the
    /// keyboard's animation, re-reading the keyboard when the view moves.
    private func watchSettling(keyboardAnimation duration: TimeInterval, curve: UIView.AnimationCurve) {
        guard let view, let window = view.window else { return }
        let now = CACurrentMediaTime()
        keyboardAnimationEnd = now + max(0, duration)
        keyboardCurve = curve
        settleUntil = keyboardAnimationEnd + Self.settleWindow
        settleFrame = view.convert(view.bounds, to: window)
        // A frame read per display refresh up to 60 Hz: enough to catch a view that settles.
        let rate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        settleLink?.preferredFrameRateRange = rate
        guard settleLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(settleTick(_:)))
        link.preferredFrameRateRange = rate
        link.add(to: .main, forMode: .common)
        settleLink = link
    }

    /// Whether a transform on the view or an ancestor holds it off the place
    /// its frames give it in the window, vertically (a sheet over it shrinks
    /// it back). A sideways slide moves nothing the keyboard's overlap reads.
    private func heldOffItsPlace(_ view: UIView, in window: UIWindow) -> Bool {
        func movesVertically(_ t: CATransform3D) -> Bool {
            abs(t.m22 - 1) > 0.0001 || abs(t.m42) > 0.01 || abs(t.m12) > 0.0001 || abs(t.m32) > 0.0001
        }
        var current: UIView? = view
        while let v = current, v !== window {
            if movesVertically(v.layer.transform) || movesVertically(v.layer.sublayerTransform) { return true }
            current = v.superview
        }
        return false
    }

    private func stopSettling() {
        settleLink?.invalidate()
        settleLink = nil
        settleFrame = nil
    }

    /// One display frame of the watch.
    @objc private func settleTick(_ link: CADisplayLink) {
        guard let view, let window = view.window else {
            stopSettling()
            return
        }
        // Past the window: keep watching, slowly, only while a transform holds the view off its
        // place. The tick that finds it back in place still re-reads before it stops.
        let past = CACurrentMediaTime() >= settleUntil
        let keepWatching = !past || (keyboard.isShown && heldOffItsPlace(view, in: window))
        if past, keepWatching {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 4, maximum: 15, preferred: 10)
        }
        reReadIfMoved(view, in: window)
        if !keepWatching { stopSettling() }
    }

    /// The view moved in its window with no layout pass (an ancestor's
    /// transform): the keyboard's overlap is measured again, and the guide
    /// moves with what is left of the keyboard's animation.
    private func reReadIfMoved(_ view: UIView, in window: UIWindow) {
        // A drag places the guide itself; its end and the next notification re-read the keyboard.
        guard leaveLink == nil, !holdingAfterDrag, !fingerDrag, !popHold.isHolding else { return }
        let frame = view.convert(view.bounds, to: window)
        guard let was = settleFrame else {
            settleFrame = frame
            return
        }
        guard abs(was.minY - frame.minY) > 0.5 || abs(was.maxY - frame.maxY) > 0.5 else { return }
        settleFrame = frame
        let constant = notifiedConstant
        guard abs(notifiedTop.constant - constant) > 0.5 else { return }
        notifiedTop.constant = constant
        view.setNeedsLayout()
        let remaining = keyboardAnimationEnd - CACurrentMediaTime()
        guard !UIAccessibility.isReduceMotionEnabled else {
            view.layoutIfNeeded()
            return
        }
        if remaining > 0.05 {
            // motion: allow finishes the system keyboard's own move, on its curve, for what is left of it (Reduce Motion lays it out at once, above).
            UIView.animate(withDuration: remaining, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction, UIView.AnimationOptions(rawValue: UInt(keyboardCurve.rawValue) << 16)]) {
                view.layoutIfNeeded()
            }
        } else {
            // motion: allow a short ease onto a keyboard that is already still (Reduce Motion lays it out at once, above).
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                view.layoutIfNeeded()
            }
        }
    }

    /// A keyboard that settled with no will-change notification after a drag
    /// (a dismissal the finger called off): back on the notified keyboard.
    private func keyboardDidChangeFrame() {
        guard leaveLink == nil else { return }
        guard holdingAfterDrag else {
            // UIKit moved the keyboard on after its will-change: the owner's next layout reads it (`refresh`).
            if !fingerDrag, !popHold.isHolding, abs(notifiedTop.constant - notifiedConstant) > 0.5 { view?.setNeedsLayout() }
            return
        }
        settleHold()
    }

    /// The hold after a drag ends on the keyboard as it was last notified.
    private func settleHold() {
        guard let view else { return }
        holdingAfterDrag = false
        stopReleaseWatch()
        refresh()
        // Out of its window: its next layout re-reads the keyboard.
        guard view.window != nil else { return announce(.ended(shown: keyboard.isShown)) }
        view.setNeedsLayout()
        let settle = {
            self.announce(.ended(shown: self.keyboard.isShown))
            view.layoutIfNeeded()
        }
        guard !UIAccessibility.isReduceMotionEnabled else { return settle() }
        // motion: allow the last few points back onto a keyboard that settled (Reduce Motion places it).
        UIView.animate(withDuration: MobileKeyboardRelease.minimumRide, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut], animations: settle)
    }

    /// From the finger's lift until the keyboard's notification: the guide rides the keyboard as drawn.
    /// A drag called off posts no will-change, and the keyboard springs back up over the composer until
    /// its did-change.
    private func watchRelease() {
        guard releaseLink == nil else { return }
        releaseMovedAt = CACurrentMediaTime()
        let link = CADisplayLink(target: LinkTarget { [weak self] in self?.releaseTick() }, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        releaseLink = link
    }

    private func stopReleaseWatch() {
        releaseLink?.invalidate()
        releaseLink = nil
        releaseFrom = nil
    }

    /// One display frame of the watch. Moves only once the drawn keyboard leaves where the lift found it:
    /// where the system draws no keyboard motion, the guide waits for the notification.
    private func releaseTick() {
        guard holdingAfterDrag, let view else { return stopReleaseWatch() }
        // A back swipe that started meanwhile keeps the stack as it is: its own end settles this
        // (`popHoldReleased`), and the wait below counts from there.
        guard !popHold.isHolding else {
            releaseMovedAt = CACurrentMediaTime()
            return
        }
        // A drag called off can leave the keyboard where it is and post nothing: the hold ends by itself.
        if CACurrentMediaTime() - releaseMovedAt > Self.releaseWait { return settleHold() }
        guard let window = view.window, let top = MobileKeyboardProbe().drawnTop(in: window) else { return }
        guard let from = releaseFrom else {
            releaseFrom = top
            return
        }
        guard abs(top - from) > 0.5 else { return }
        if abs(top - releaseLast) > 0.5 { releaseMovedAt = CACurrentMediaTime() }
        releaseLast = top
        let local = view.convert(CGPoint(x: 0, y: top), from: window).y
        let constant = min(-restInset, max(dragDockedTop, local) - view.bounds.maxY)
        guard abs(notifiedTop.constant - constant) > 0.01 else { return }
        notifiedTop.constant = constant
        announce(.pulled(constant + view.bounds.maxY - dragDockedTop))
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    private func placeUnderFinger(_ pan: UIPanGestureRecognizer, in view: UIView) {
        // UIKit draws the keyboard's top edge here once the finger is past its docked place.
        let under = pan.location(in: view).y + max(0, view.keyboardLayoutGuide.keyboardDismissPadding)
        announce(.pulled(min(view.bounds.maxY, max(dragDockedTop, under)) - dragDockedTop))
        let constant = min(-restInset, max(dragDockedTop, under) - view.bounds.maxY)
        guard abs(notifiedTop.constant - constant) > 0.01 else { return }
        notifiedTop.constant = constant
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let view else { return }
        switch pan.state {
        case .began:
            // Only a drag over a shown keyboard can move it.
            let restingTop = view.bounds.maxY - (usesBottomSafeArea ? view.safeAreaInsets.bottom : 0)
            let top = guide.layoutFrame.minY
            dragTook = false
            guard !fingerDrag, leaveLink == nil, top < restingTop - 0.5 else { return }
            dragTook = true
            // A back swipe carries the page away: the stack stays as it is until that ends, and the next
            // step after it takes the keyboard up if it is still shown.
            guard !popHold.isHolding else { return }
            holdingAfterDrag = false
            stopReleaseWatch()
            // The docked place also for a keyboard caught on its way back up from an earlier drag.
            dragDockedTop = view.bounds.maxY + notifiedConstant
            announce(.began)
            fingerDrag = true
        case .changed:
            guard !popHold.isHolding else { return }
            if dragTook, !fingerDrag, !holdingAfterDrag, keyboard.isShown {
                dragDockedTop = view.bounds.maxY + notifiedConstant
                announce(.began)
                fingerDrag = true
            }
            guard fingerDrag else { return }
            placeUnderFinger(pan, in: view)
        case .possible:
            break
        default:
            dragTook = false
            guard fingerDrag else { return }
            // A held main thread brings the finger's last way with its lift, in one step. Without it a drag
            // that had passed the keyboard ended as one that never reached it.
            if pan.state == .ended { placeUnderFinger(pan, in: view) }
            // A keyboard the drag moved holds where the finger left it until UIKit's
            // notification for where it goes next.
            fingerDrag = false
            let notified = notifiedConstant
            if abs(notifiedTop.constant - notified) > 0.5 {
                holdingAfterDrag = true
                watchRelease()
            } else {
                notifiedTop.constant = notified
                announce(.ended(shown: keyboard.isShown))
            }
        }
    }
}

/// Breaks a display link's retain of the dock.
@MainActor
private final class LinkTarget: NSObject {
    private let frame: () -> Void?
    /// `frame` returns nil once the dock is gone.
    init(_ frame: @escaping () -> Void?) { self.frame = frame }
    @objc func tick(_ link: CADisplayLink) {
        if frame() == nil { link.invalidate() }
    }
}
#endif
