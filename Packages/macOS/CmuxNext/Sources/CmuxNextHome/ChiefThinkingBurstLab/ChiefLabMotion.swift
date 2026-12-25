import SwiftUI

// MARK: - Motion

/// The lab's motion values. Springs without bounce settle with no overshoot and keep their velocity
/// when a new burst message interrupts them; every user of these checks Reduce Motion first.
enum LabMotion {
    /// A bubble arriving, the stack moving: fast and critically damped.
    static let settle = Animation.spring(duration: 0.26, bounce: 0)
    /// A surface changing shape (the orb's width, the shelf folding).
    static let morph = Animation.spring(duration: 0.34, bounce: 0)
    /// Text swapping in place.
    static let swap = Animation.easeOut(duration: 0.16)

    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

// MARK: - Pressable button

/// Press feedback: scale 0.96 on press, 140ms ease-out back; weight never changes.
struct ChiefTactileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// MARK: - Breathing dot

/// The "working" mark shared by every style: a dot whose opacity breathes on a 1.6s cycle while
/// `active`. Computed from the frame clock (no repeating animation to leak into layout); still and full
/// under Reduce Motion.
struct LabBreathingDot: View {
    var size: CGFloat = 6
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active || reduceMotion)) { context in
            let opacity: Double = {
                guard active, !reduceMotion else { return active ? 0.8 : 0.35 }
                let t = context.date.timeIntervalSinceReferenceDate
                return 0.35 + 0.5 * (0.5 + 0.5 * sin(t * 2 * .pi / 1.6))
            }()
            Circle()
                .fill(Color.primary.opacity(opacity))
                .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
