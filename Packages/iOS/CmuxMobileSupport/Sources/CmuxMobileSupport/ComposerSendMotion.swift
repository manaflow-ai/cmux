public import Foundation

/// How a composer's send button comes and goes, the same in every composer: the agent chat's
/// (SwiftUI), Chief's and New Message's (UIKit, `ConversationComposerView`), and the terminal's send
/// as it turns on and off.
///
/// Aziz, 2026-12-04 (T18), with a recording of the agent chat's send arrow popping in and out:
/// "make the appearance of the send button and disappearance of it have a nice but subtle
/// transition just like the ChatGPT app does". ChatGPT's send grows in from a little smaller as it
/// fades in, and shrinks and fades the same way when the draft empties; nothing beside it jumps.
///
/// Apple HIG, Motion: "Aim for brevity and precision in feedback animations", "generally avoid
/// adding motion to UI interactions that occur frequently" (a first letter is typed often, so the
/// move is small: 70% to full size) and "Let people cancel motion... don't make people wait for an
/// animation to complete": a quarter-second spring with no bounce, and a tap on the button while it
/// is still growing in sends (UIKit's takes touches while it animates). HIG Accessibility,
/// Reduce Motion: "reducing automatic and repetitive animations, including zooming, scaling" and
/// "Replacing transitions in x-, y-, and z-axes with fades": with Reduce Motion on, a fade alone.
public struct ComposerSendMotion: Sendable, Equatable {
    /// Reduce Motion is on: the button fades, it never scales.
    public let reducesMotion: Bool

    public init(reduceMotion: Bool) {
        reducesMotion = reduceMotion
    }

    /// The scale the button grows in from and shrinks out to (1 with Reduce Motion: no zoom).
    public var hiddenScale: Double { reducesMotion ? 1 : 0.7 }

    /// The opacity of a hidden button: it fades all the way in and out.
    public var hiddenOpacity: Double { 0 }

    /// How long it takes: the spring's perceived duration, or the fade's with Reduce Motion.
    public var duration: TimeInterval { reducesMotion ? 0.2 : 0.25 }

    /// The spring's bounce: none, so the button never grows past its size and settles back.
    public var bounce: Double { 0 }
}

#if canImport(SwiftUI)
public import SwiftUI

extension ComposerSendMotion {
    /// The send button's (and the control it takes the place of) insertion and removal.
    public var transition: AnyTransition {
        reducesMotion ? .opacity : .scale(scale: CGFloat(hiddenScale)).combined(with: .opacity)
    }

    /// The animation the transition and the composer's row ride: a critically damped spring, or an
    /// ease-in-out fade with Reduce Motion.
    public var animation: Animation {
        reducesMotion ? .easeInOut(duration: duration) : .spring(duration: duration, bounce: bounce)
    }
}

extension View {
    /// A composer's send button, or the control it takes the place of (agent chat's voice button):
    /// it grows in from 70% while it fades in, and shrinks and fades as it goes; with Reduce Motion
    /// on it only fades (`ComposerSendMotion`). Put it on the view inside the `if` that shows it. The
    /// transition carries its own animation, so it moves whether or not the change that shows it is
    /// animated, and it fades with Reduce Motion even where the row around it does not move.
    public func composerSendTransition() -> some View {
        modifier(ComposerSendTransitionModifier())
    }

    /// Animates a change of `value` (the send button turning on or off, its fill) with the send
    /// button's motion: the spring, or a fade with Reduce Motion.
    public func composerSendAnimation<V: Equatable>(value: V) -> some View {
        modifier(ComposerSendAnimationModifier(value: value))
    }
}

private struct ComposerSendTransitionModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let motion = ComposerSendMotion(reduceMotion: reduceMotion)
        content.transition(motion.transition.animation(motion.animation))
    }
}

private struct ComposerSendAnimationModifier<V: Equatable>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(ComposerSendMotion(reduceMotion: reduceMotion).animation, value: value)
    }
}
#endif

#if canImport(UIKit)
public import UIKit

extension ComposerSendMotion {
    /// The send motion for this process now (Settings > Accessibility > Motion > Reduce Motion).
    @MainActor public static var current: ComposerSendMotion {
        ComposerSendMotion(reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    /// Shows or hides a UIKit composer's send button, cross-fading `replaced` (the microphone it
    /// stands in for) in its place. `animated: false` sets the end state now, inside whatever
    /// animation the caller runs (a send that clears the field, an attachment added: Messages swaps
    /// them at once). The button keeps taking touches while it moves (`.allowUserInteraction`); a
    /// hidden one is at opacity 0, which UIKit's hit test skips.
    @MainActor public func apply(showing show: Bool, send: UIView, replaced: UIView?, animated: Bool) {
        let hiddenTransform = CGAffineTransform(scaleX: CGFloat(hiddenScale), y: CGFloat(hiddenScale))
        let changes = {
            send.alpha = show ? 1 : CGFloat(self.hiddenOpacity)
            send.transform = show ? .identity : hiddenTransform
            replaced?.alpha = show ? 0 : 1
        }
        guard animated else { return changes() }
        let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        if reducesMotion {
            // motion: allow crossfade (Reduce Motion's form: opacity only, the transform stays identity).
            UIView.animate(withDuration: duration, delay: 0, options: options.union(.curveEaseInOut), animations: changes)
        } else {
            UIView.animate(springDuration: duration, bounce: CGFloat(bounce), options: options, animations: changes)
        }
    }
}
#endif
