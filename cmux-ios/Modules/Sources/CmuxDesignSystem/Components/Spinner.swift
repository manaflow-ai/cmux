import SwiftUI

/// The app's one spinner: a thin arc that turns clockwise once per `Motion.spinnerPeriod`.
///
/// Under Reduce Motion it still turns (it is the only sign that work is happening), as the
/// system's own activity indicator does.
public struct Spinner: View {
    let size: CGFloat
    let tint: ColorToken

    public init(size: CGFloat = 20, tint: ColorToken = Palette.label2) {
        self.size = size
        self.tint = tint
    }

    public var body: some View {
        TimelineView(.animation) { context in
            let turns = context.date.timeIntervalSinceReferenceDate / Motion.spinnerPeriod
            Circle()
                .trim(from: 0.08, to: 0.78)
                .stroke(tint, style: StrokeStyle(lineWidth: max(1.5, size / 10), lineCap: .round))
                .rotationEffect(.degrees(turns.truncatingRemainder(dividingBy: 1) * 360))
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}
