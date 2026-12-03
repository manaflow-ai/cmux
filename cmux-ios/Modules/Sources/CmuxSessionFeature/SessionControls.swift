import CmuxDesignSystem
import CmuxDomain
import SwiftUI

// The sign-in sheet's controls, with the values the sheet has always had. They sit here, not in
// the design system, because its capsule differs where it shows (held and disabled looks).

/// The sheet's one solid capsule: the neutral fill (black in light, white in dark), 52 pt, full
/// width, growing with Dynamic Type. Held: the pressed wash over the fill, the label unchanged.
/// Disabled: the same capsule at 40%. Loading: a spinner in place of the label, the width kept,
/// and no second tap.
struct SolidCapsuleButton: View {
    let title: String
    let isLoading: Bool
    let action: () -> Void

    init(_ title: String, isLoading: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isLoading = isLoading
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(isLoading ? 0 : 1)
                if isLoading { Spinner(tint: Palette.onAccent) }
            }
        }
        .buttonStyle(SolidCapsuleStyle())
        .allowsHitTesting(!isLoading)
    }
}

private struct SolidCapsuleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration)
    }

    private struct Content: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(Typeface.cta)
                .foregroundStyle(Palette.onAccent)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Sizing.ctaInlinePadding)
                // Grows with Dynamic Type instead of clipping its label.
                .padding(.vertical, Spacing.m)
                .frame(minHeight: Sizing.ctaLarge)
                .pressFill(configuration.isPressed, rest: Palette.accent, in: Capsule())
                .contentShape(.capsule)
                .opacity(isEnabled ? 1 : 0.4)
        }
    }
}

/// A plain text button in `label`, `cta` font, at least 44 pt tall. Held: the pressed wash behind
/// the words; the words never dim.
struct TextButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Typeface.cta)
                .foregroundStyle(Palette.label)
                .frame(minHeight: Sizing.touch)
                .contentShape(.rect)
        }
        .buttonStyle(PressFillStyle())
    }
}

/// The pressed look of a plain button: the label stays exactly as it is and only the fill behind
/// it changes.
private struct PressFillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .tint(Color.primary)
            .pressFill(configuration.isPressed, in: RoundedRectangle(cornerRadius: Spacing.s, style: .continuous))
    }
}

extension View {
    /// `rest` behind the view in `shape`, with the pressed wash over it while `isPressed`.
    fileprivate func pressFill(_ isPressed: Bool, rest: ColorToken? = nil, in shape: some Shape) -> some View {
        background {
            ZStack {
                if let rest { shape.fill(rest) }
                shape.fill(Palette.fillPressed).opacity(isPressed ? 1 : 0)
            }
        }
    }

    /// An inset input field's ground: `surfaceRaised`, radius 14, at least 52 pt tall, growing
    /// with its text so it never clips.
    func sessionInputField() -> some View {
        padding(.horizontal, Spacing.l)
            .padding(.vertical, 14)
            .frame(minHeight: Sizing.input)
            .background(Palette.surfaceRaised, in: .rect(cornerRadius: Radius.input, style: .continuous))
    }

    /// Animates changes of `value` with `animation`; with Reduce Motion the change lands in one
    /// frame instead.
    func animationUnlessReduceMotion(_ animation: Animation, value: some Equatable) -> some View {
        modifier(UnlessReduceMotion(animation: animation, value: value))
    }
}

private struct UnlessReduceMotion<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

/// A horizontal shake: the "invalid" answer. Increment `trigger` to play.
struct ShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    init(trigger: Int) {
        animatableData = CGFloat(trigger)
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let offsets = Motion.shakeOffsets
        let t = animatableData - animatableData.rounded(.down)
        guard t > 0 else { return ProjectionTransform(.identity) }
        let position = t * CGFloat(offsets.count - 1)
        let i = Int(position)
        let fraction = position - CGFloat(i)
        let a = offsets[i], b = offsets[min(i + 1, offsets.count - 1)]
        return ProjectionTransform(CGAffineTransform(translationX: a + (b - a) * fraction, y: 0))
    }
}

/// Once a second from `from`, stopping after the first tick at or past `until`: a countdown
/// ("Resend in 0:12") whose text no longer changes once it reaches its end ("Resend code") draws
/// that text once, not every second.
struct CountdownSchedule: TimelineSchedule, Sendable {
    let from: Date
    let until: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(ticks: PeriodicTimelineSchedule(from: from, by: 1).entries(from: startDate, mode: mode), until: until)
    }

    struct Entries: Sequence, IteratorProtocol {
        var ticks: PeriodicTimelineSchedule.Entries
        let until: Date
        var ended = false

        mutating func next() -> Date? {
            guard !ended, let date = ticks.next() else { return nil }
            if date >= until { ended = true }
            return date
        }
    }
}

extension UserFacingError {
    /// The error as the one line an inline message shows: what happened, then what to do.
    var line: String {
        guard let message, !message.isEmpty else { return title }
        // A message that already says what happened stands alone.
        if message.hasPrefix(title) { return message }
        let ended = title.last.map { ".!?".contains($0) } ?? false
        return ended ? "\(title) \(message)" : "\(title). \(message)"
    }
}
