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
    /// The keyboard height the screen was last laid out on, outside a hold (`keyboard(inset:)`).
    @ObservationIgnored private var laidOut: CGFloat = 0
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

    private func keyboardChanged(end: CGRect?) {
        guard let end, let hold else { return }
        if hold.holds(keyboardEnd: end) {
            if held == nil { held = laidOut }
            return
        }
        // The keyboard came back where it was after a cancelled swipe: the inset has it again.
        if held != nil { held = nil }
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
