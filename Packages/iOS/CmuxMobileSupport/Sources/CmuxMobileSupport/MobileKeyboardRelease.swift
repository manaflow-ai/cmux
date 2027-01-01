#if canImport(UIKit)
public import SwiftUI
public import UIKit

/// Layout that rides the keyboard's own animation, with a floor on how short that ride may be.
///
/// UIKit posts the keyboard's frame notifications inside the keyboard's animation, and a composer lays out
/// there so it moves on the keyboard's curve. When a finger lets go of an interactive dismissal (a pull on
/// the transcript or on the bar), UIKit finishes it in whatever time the finger's speed leaves: 0.04 to
/// 0.09 s in ComposerPullDownFramesUITests. On the keyboard's curve (7) a ride that short covered about 60%
/// of the way and the rest landed in one frame: 61 pt in Chief, 192 pt in the agent chat (the last-frame
/// snap in Aziz's 2026-12-15 recording). Under ``minimumRide`` the layout eases out over that floor
/// instead, from where the composer is drawn, so it lands smoothly a few frames after the keyboard.
public struct MobileKeyboardRelease {
    public init() {}
    /// The shortest ride (s) a composer takes after the keyboard.
    public static let minimumRide: TimeInterval = 0.22

    /// The same ride for a SwiftUI view on the keyboard, read inside the keyboard's animation, so a
    /// SwiftUI bar and the UIKit content above it move together: the ease-out of ``ride(_:)`` for a
    /// short one, else the keyboard's own spring. Nil outside an animation: place it at once.
    @MainActor
    public static var animation: Animation? {
        let remaining = UIView.inheritedAnimationDuration
        guard remaining > 0 else { return nil }
        // motion: allow the keyboard's own time under Reduce Motion, as `ride` does.
        if UIAccessibility.isReduceMotionEnabled { return .easeOut(duration: remaining) }
        // motion: allow the UIKit ease in `ride`, and the system keyboard's spring (curve 7).
        return remaining <= minimumRide ? .easeOut(duration: minimumRide) : .interpolatingSpring(mass: 3, stiffness: 1000, damping: 500)
    }

    /// Lays out `body` in the keyboard's animation, or over ``minimumRide`` with an ease-out when the
    /// keyboard's remaining animation is shorter. Outside an animation it lays out at once.
    @MainActor
    public static func ride(_ body: @escaping () -> Void) {
        let remaining = UIView.inheritedAnimationDuration
        guard remaining > 0 else {
            body()
            return
        }
        guard remaining < minimumRide, !UIAccessibility.isReduceMotionEnabled else {
            // motion: allow rides the system keyboard's own animation (its curve and remaining time).
            UIView.animate(withDuration: remaining, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: body)
            return
        }
        // motion: allow a short ease after a keyboard UIKit sends off in a few frames; Reduce Motion rides the keyboard's own (above).
        UIView.animate(withDuration: minimumRide, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .overrideInheritedDuration,
                                 .overrideInheritedCurve, .curveEaseOut],
                       animations: body)
    }
}
#endif
