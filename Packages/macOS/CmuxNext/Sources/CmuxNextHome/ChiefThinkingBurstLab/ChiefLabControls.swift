import SwiftUI

/// Press feedback for every lab control: a 0.97 scale that returns when the press is let go mid-way.
struct LabPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : LabMotion.quick, value: configuration.isPressed)
    }
}

/// A turn's or step's elapsed time in fixed-width digits. Only this leaf reads the display clock,
/// so a tick redraws the number and nothing around it.
struct LabElapsedText: View {
    let store: ChiefThinkingBurstLabStore
    let since: Date
    var until: Date?

    var body: some View {
        Text(LabFormat.seconds((until ?? store.now).timeIntervalSince(since)))
            .monospacedDigit()
    }
}

/// One step's time: counting while it runs, its final time after.
struct LabStepDuration: View {
    let store: ChiefThinkingBurstLabStore
    let step: LabTraceStep

    var body: some View {
        Text(LabFormat.seconds(step.status == .running ? step.elapsed(at: store.now) : step.duration))
            .monospacedDigit()
    }
}
