#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import UIKit

/// The keyboard height the tab screen lays its bottom row out on while a back swipe carries the screen
/// away (`MobileKeyboardPopHold`).
///
/// UIKit slides the keyboard out with the screen as the pop runs and posts it hiding as the pop starts;
/// SwiftUI's keyboard inset then went to 0 inside the keyboard's animation, so the page's accessory row
/// (an agent chat's composer) dropped to its resting place while the keyboard slid on with the page, and
/// a cancelled swipe brought it back up in one jump (Aziz, 2026-12-17). While the hold runs, `held` is
/// the keyboard's height as it was before the pop, and the screen lays out on it instead of the inset.
@MainActor
@Observable
final class KeyboardPopCarry {
    /// The keyboard's height from the screen's bottom edge to lay out on, while a pop holds it.
    private(set) var held: CGFloat?
    /// How far (pt) a finger has pulled the keyboard down from `held`: the bottom row alone follows it
    /// (`PulledRow`). The screen stays laid out on the docked keyboard meanwhile, so a drag of a
    /// chat's messages lays out one offset a frame, not the whole tab screen.
    private(set) var pulled: CGFloat = 0
    private enum Drag { case none, pulling, settling(shown: Bool) }
    @ObservationIgnored private var drag = Drag.none
    @ObservationIgnored private var dragSerial = 0
    /// The dock whose drag the row follows. One that went with its page mid-drag announces no end.
    @ObservationIgnored private weak var pullingDock: MobileKeyboardDock?
    @ObservationIgnored private var hold: MobileKeyboardPopHold?
    /// The keyboard height the screen was last laid out on, outside a hold (`keyboard(inset:)`).
    @ObservationIgnored private var laidOut: CGFloat = 0
    /// The bottom safe area while nothing holds the keyboard (`safeBottom`).
    @ObservationIgnored private var laidOutBottom: CGFloat?
    @ObservationIgnored private weak var view: UIView?
    @ObservationIgnored private let observers = Observers()

    fileprivate func attach(_ view: UIView) {
        guard self.view !== view else { return }
        self.view = view
        let hold = MobileKeyboardPopHold(view: view)
        hold.onRelease = { [weak self] in
            guard let self, self.held != nil else { return }
            // motion: allow a short ease onto a keyboard that did not come back after a cancelled back swipe (Reduce Motion places it).
            withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.25)) { self.held = nil }
        }
        self.hold = hold
        guard observers.tokens.isEmpty else { return }
        let names = [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification]
        observers.tokens = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                MainActor.assumeIsolated { self?.keyboardChanged(end: end) }
            }
        }
        // No queue: it runs inside the dock's post, and so inside the animation of a drag's end.
        observers.tokens.append(NotificationCenter.default.addObserver(forName: MobileKeyboardDock.dismissalNotification, object: nil, queue: nil) { [weak self] note in
            guard let (dock, window, dismissal) = MobileKeyboardDock.dismissal(in: note) else { return }
            MainActor.assumeIsolated { // main-proof: MobileKeyboardDock, on the main actor, posts it
                guard let self, window === self.view?.window else { return }
                self.pullingDock = dock
                self.dismissal(dismissal)
            }
        })
    }

    /// The keyboard height to lay the screen out on, from SwiftUI's keyboard inset (`inset`).
    ///
    /// Read as the screen's body is made. The hosting view lays the screen out on the hide UIKit posts as
    /// the pop starts, inside the keyboard's animation, before any keyboard observer of ours runs; the
    /// interactive pop then drives that animation with the finger. Holding only from the notification put
    /// the row back without an animation while the move down stayed on as a drawn offset, and the composer
    /// was drawn a keyboard's height too high through the swipe. So a lower inset while a pop carries the
    /// screen away keeps the height laid out before it, from the first layout of the hide.
    func keyboard(inset: CGFloat) -> CGFloat {
        if let held { return held }
        if inset < laidOut, let view, MobileKeyboardPopHold.popCarrying(view) != nil { return laidOut }
        laidOut = inset
        return inset
    }

    /// The screen's bottom safe area. While a finger takes the keyboard through the last points over the
    /// screen's edge, SwiftUI counts that part of the inset as the keyboard's and not the screen's, down to
    /// half of it and back: the row went 15 pt below its resting place and came up again. Held as it was.
    func safeBottom(_ inset: CGFloat) -> CGFloat {
        if held != nil { return laidOutBottom ?? inset }
        laidOutBottom = inset
        return inset
    }

    /// A finger moves the keyboard over a page (`MobileKeyboardDock`). SwiftUI's own keyboard inset
    /// follows it too, but at the let-go it goes to its end in the hundredths of a second UIKit gives the
    /// hide (0.011 s measured): the row crossed 187 pt in one frame. The row settles with the page's
    /// content instead, on the same ease.
    private func dismissal(_ dismissal: MobileKeyboardDock.Dismissal) {
        switch dismissal {
        case .began:
            guard laidOut > 0, hold?.isHolding != true else { return }
            drag = .pulling
            dragSerial += 1
            held = laidOut
        case let .pulled(distance):
            guard case .pulling = drag, pulled != distance else { return }
            pulled = distance
        case let .ended(shown):
            guard case .pulling = drag else { return }
            drag = .settling(shown: shown)
            let serial = dragSerial
            withAnimation(MobileKeyboardRelease.animation) {
                pulled = 0
                held = shown ? laidOut : 0
                // A back swipe before the row lands must not bring the gone keyboard's height back.
                if !shown { laidOut = 0 }
            } completion: { [weak self] in
                // The keyboard's inset is there too by now.
                guard let self, self.dragSerial == serial, case .settling = self.drag else { return }
                self.drag = .none
                self.held = nil
            }
        }
    }

    private func keyboardChanged(end: CGRect?) {
        guard let end, let hold else { return }
        switch drag {
        case .pulling:
            guard pullingDock == nil else { return }
            drag = .none
            pulled = 0
            held = nil
            return
        case let .settling(shown):
            let shows = view?.window.map { end.height > 0 && end.minY < $0.screen.bounds.maxY - 1 } ?? false
            // Turned round before the row landed, or at a new height (a rotation): on the keyboard's own way.
            guard shows != shown || (shows && abs(end.height - laidOut) > 1) else { return }
            drag = .none
            withAnimation(MobileKeyboardRelease.animation) { held = nil }
            return
        case .none: break
        }
        if hold.holds(keyboardEnd: end) {
            if held == nil { held = laidOut }
            return
        }
        // The keyboard came back where it was after a cancelled swipe: the inset has it again.
        if held != nil { held = nil }
    }

    /// The bottom row under a finger's pull: its own view, so a drag's frame updates nothing else.
    struct PulledRow: ViewModifier {
        /// Nil for a row that is not on screen: it reads nothing, so a pull does not run it.
        let carry: KeyboardPopCarry?
        /// From the docked row down to where it rests with no keyboard.
        let room: CGFloat

        func body(content: Content) -> some View {
            content.offset(y: min(carry?.pulled ?? 0, max(0, room)))
        }
    }

    /// The notification observers, removed with the carry.
    final class Observers: @unchecked Sendable {
        var tokens: [NSObjectProtocol] = []
        deinit {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
        }
    }

    /// A view of the tab screen's full frame, so the hold finds the screen's navigation controller.
    struct Probe: UIViewRepresentable {
        let carry: KeyboardPopCarry

        func makeUIView(context: Context) -> ProbeView {
            let view = ProbeView()
            view.carry = carry
            return view
        }

        func updateUIView(_ view: ProbeView, context: Context) {
            view.carry = carry
        }
    }

    final class ProbeView: UIView {
        weak var carry: KeyboardPopCarry?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { carry?.attach(self) }
        }
    }
}
#endif
