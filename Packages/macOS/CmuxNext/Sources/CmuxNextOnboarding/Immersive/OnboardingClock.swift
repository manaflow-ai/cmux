import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// Sanctioned cancelable delay helper for onboarding choreography built on `DemandTimer` +
/// `FirstOutcome`, ensuring cancelled steps cancel their underlying dispatch timer with zero
/// idle wakeups.
@MainActor
public struct OnboardingClock {
    public init() {}
    public static func pause(milliseconds: Int, reason: String = "step") async {
        guard milliseconds > 0, !Task.isCancelled else { return }
        let done = FirstOutcome<Void>()
        let timer = DemandTimer(owner: "ImmersiveOnboarding.\(reason)")
        timer.schedule(after: .milliseconds(milliseconds), reason: reason) {
            done.resolve(())
        }
        await withTaskCancellationHandler {
            await done.value()
        } onCancel: {
            timer.cancel()
            done.resolve(())
        }
        timer.cancel()
    }
}
