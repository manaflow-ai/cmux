import CmuxNextCompat
package import Foundation

/// The settings card owns grant state and helper restarts. Setup only observes it.
@MainActor
package protocol SetupPermissionProvider: AnyObject {
    var helperAppURL: URL? { get }
    var stepPermissions: ComputerUsePermissions { get }
    func recheck()
    func recheckAfterGrant()
    func endGrantWatch()
    func enable()
    func open(_ pane: ComputerUsePermissionPane)
    func prepareRestart() -> (@MainActor () async -> Void)?
}

/// The onboarding step's view of Computer Use Setup (`ComputerUseSetup`): the same grants the Settings card and the
/// palette action show, pushed on each change (no read of its own, no poll). Showing the step reads the grants again.
@MainActor
package final class SetupComputerUsePermissionSource: ComputerUsePermissionSource {
    private let setup: any SetupPermissionProvider
    /// The person's own input backs the gesture now (`PersonInputLedger.backsNow`, cmux#65901); by default never.
    private let personGesture: @MainActor () -> Bool

    package init(setup: any SetupPermissionProvider, personGesture: @escaping @MainActor () -> Bool = { false }) {
        self.setup = setup
        self.personGesture = personGesture
    }

    package var helperAppURL: URL? { setup.helperAppURL }
    package var personGestureNow: Bool { personGesture() }

    package func permissions() -> AsyncStream<ComputerUsePermissions> {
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

    package func openSettings(_ pane: ComputerUsePermissionPane) { setup.open(pane) }

    package func restart() {
        guard let restart = setup.prepareRestart() else { return }
        // task-owner: one helper restart from the person's click in the step.
        Task { await restart() }
    }

    package func enable() { setup.enable() }

    package func recheck() { setup.recheck() }

    package func recheckAfterGrant() { setup.recheckAfterGrant() }
}
