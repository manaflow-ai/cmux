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
    @ObservationIgnored private var hold: MobileKeyboardPopHold?
    /// The keyboard's overlap of the screen as last followed.
    @ObservationIgnored private var followed: CGFloat = 0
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
    }

    private func keyboardChanged(end: CGRect?) {
        guard let end, let hold, let view, let window = view.window else { return }
        if hold.holds(keyboardEnd: end) {
            guard held == nil else { return }
            held = followed
            // The hosting view may already have laid the screen out on the hide inside the keyboard's
            // animation, which the interactive pop runs with the finger: the row's move down stayed
            // on as a drawn offset after `held` put it back without one, and the composer was drawn
            // a keyboard's height too high through the swipe (iOS 26.5 and 27.2). Laid out again
            // here, in the same animation, the move back runs beside it and the two cancel.
            if let screen = Self.screenView(of: view) {
                screen.setNeedsLayout()
                screen.layoutIfNeeded()
            }
            return
        }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        let page = view.convert(view.bounds, to: window)
        followed = MobileKeyboardReservation(keyboardFrameInWindow: frame, viewFrameInWindow: page).height
        // The keyboard came back where it was after a cancelled swipe: the inset has it again.
        if held != nil { held = nil }
    }

    /// The view of the controller that hosts `view` (the tab screen's hosting view).
    private static func screenView(of view: UIView) -> UIView? {
        var current: UIView? = view
        while let candidate = current {
            if candidate.next is UIViewController { return candidate }
            current = candidate.superview
        }
        return nil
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
