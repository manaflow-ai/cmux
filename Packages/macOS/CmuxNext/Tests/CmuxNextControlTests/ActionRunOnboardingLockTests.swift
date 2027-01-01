import CmuxNextActions
@testable import CmuxNextControl
import Testing

/// While the first-launch onboarding walk is open its action lock refuses most actions. `action.run`
/// says so: code `disabled` (what callers already match) with `data.reason` `onboarding_open` and a
/// message that names the walk. A bare "is disabled right now" read as a broken app to a launch harness.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ActionRunOnboardingLockTests {
    @MainActor final class Log {
        var runs = 0
        var rejected: [String] = []
    }

    private func run(_ action: String, lock: (@MainActor (ActionID, ActionInvocation) -> Bool)?) async -> (ControlError?, Int) {
        let registry = ActionRegistry.standard()
        let log = Log()
        registry.register(Action(id: ActionID(rawValue: action), title: "Locked Test", handler: { log.runs += 1 }))
        registry.onboardingActionAllowed = lock
        let bridge = RegistryControlBridge(registry: registry)
        let router = ControlRouter(identity: testIdentity(), executor: bridge, configuration: .loadTolerant)
        bridge.attach(to: router)
        defer { bridge.detach() }
        let reply = await router.handle(ControlRequest(id: "1", method: "action.run", params: [
            "action": .string(action), "idempotency_key": "k-lock", "origin": "script",
        ]))
        return (reply.failure, log.runs)
    }

    @Test func aRunTheOnboardingLockRefusesSaysOnboardingIsOpen() async throws {
        let (failure, runs) = await run("test.locked", lock: { _, _ in false })
        let error = try #require(failure)
        #expect(runs == 0)
        #expect(error.code == "disabled")
        #expect(error.data?["reason"]?.stringValue == "onboarding_open")
        #expect(error.data?["action"]?.stringValue == "test.locked")
        #expect(error.message == "test.locked is blocked while onboarding is open")
        #expect(error.data?["state"]?.stringValue == "rejected")
    }

    @Test func aRunTheLockAllowsRuns() async {
        let (failure, runs) = await run("test.locked", lock: { id, _ in id.rawValue == "test.locked" })
        #expect(failure == nil)
        #expect(runs == 1)
    }

    @Test func noLockNoReason() async {
        let (failure, runs) = await run("test.locked", lock: nil)
        #expect(failure == nil)
        #expect(runs == 1)
    }

    @Test func theLockTellsItsOwnerOfTheRefusal() {
        let registry = ActionRegistry.standard()
        let log = Log()
        registry.onboardingActionAllowed = { _, _ in false }
        registry.onOnboardingActionRejected = { id, _ in log.rejected.append(id.rawValue) }
        #expect(ActionLock.reason(in: registry, for: "splitRight", ActionInvocation()) == ActionLock.onboardingOpen)
        #expect(log.rejected == ["splitRight"])
        registry.onboardingActionAllowed = nil
        #expect(ActionLock.reason(in: registry, for: "splitRight", ActionInvocation()) == nil)
    }
}
