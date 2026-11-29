import AppKit
import CmuxNextCompat
import CmuxNextOnboarding
import Observation

/// The onboarding step's view of Computer Use Setup (`ComputerUseSetup`): the same grants the Settings card and the
/// palette action show, pushed on each change (no read of its own, no poll). Showing the step reads the grants again.
@MainActor
final class AppComputerUsePermissionSource: ComputerUsePermissionSource {
    private let setup: ComputerUseSetup
    /// The person's own input backs the gesture now (`PersonInputLedger.backsNow`, cmux#65901); by default never.
    private let personGesture: @MainActor () -> Bool

    init(setup: ComputerUseSetup, personGesture: @escaping @MainActor () -> Bool = { false }) {
        self.setup = setup
        self.personGesture = personGesture
    }

    var helperAppURL: URL? { setup.helperAppURL }
    var personGestureNow: Bool { personGesture() }

    func permissions() -> AsyncStream<ComputerUsePermissions> {
        let setup = setup
        setup.recheck()
        let (stream, continuation) = AsyncStream<ComputerUsePermissions>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: follows the setup's grants until the step's stream ends (onTermination cancels).
        let task = Task { @MainActor in
            for await value in ObservationStream({ setup.stepPermissions }) {
                continuation.yield(value)
            }
            // The step ended (its window closed): a drop's restart-once no longer applies.
            setup.endGrantWatch()
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func openSettings(_ pane: ComputerUsePermissionPane) { setup.open(pane) }

    func restart() {
        guard let restart = setup.prepareRestart() else { return }
        // task-owner: one helper restart from the person's click in the step.
        Task { await restart() }
    }

    func enable() { setup.enable() }

<<<<<<< Updated upstream
    func recheck() { setup.recheck() }

    func recheckAfterGrant() { setup.recheckAfterGrant() }
=======
    func recheck() {
        setup.recheck()
    }

    func recheckAfterGrant() {
        setup.recheckAfterGrant()
    }
>>>>>>> Stashed changes
}
