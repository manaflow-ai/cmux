import CmuxNextActions
import CmuxNextCloud
import CmuxNextDaemonService

/// A run that names a Cloud machine the app does not hold yet. The app's machines are whatever its
/// last list showed: just after launch that list may not have loaded, and a list can leave out a
/// machine that runs (2026-11-29: the app relaunched at 06:09:31Z, refused a send to a running
/// machine as "No Cloud machine has the id" at 06:09:38Z, and the machine was still running at
/// 06:26Z). Before refusing, ``CloudHandlers/bind(_:_:reason:_:)`` waits for the first list and then
/// reads the machine's own record (``CloudService/confirmRecord(_:)``); only a platform not_found or a
/// destroyed record answers unknownMachine. A machine it finds runs the action again.
@MainActor
struct CloudMachineMiss {
    let id: String
    private let services: AppServices

    /// The id ``CloudHandlers/machine(_:_:)`` last missed, with the services it looked in. Main-actor
    /// state a bound run clears before its body and takes right after it throws, so it never outlives a run.
    private static var last: (id: String, services: Weak)?
    private final class Weak { weak var services: AppServices?; init(_ services: AppServices) { self.services = services } }

    static func note(_ id: String, _ services: AppServices) { last = (id, Weak(services)) }
    static func clear() { last = nil }

    /// The miss `error` is, when the run named that machine and the pick refused it as not found.
    static func take(_ error: any Error, _ invocation: ActionInvocation) -> CloudMachineMiss? {
        defer { last = nil }
        guard let last, let services = last.services.services, (error as? ActionFailure)?.isNotFound == true,
              invocation.target?.kind == .machine, invocation.target?.id == last.id else { return nil }
        return CloudMachineMiss(id: last.id, services: services)
    }

    /// Confirms the machine, then runs `body` again; refusals of that second run are the run's.
    func confirmingRun(_ registry: ActionRegistry, body: @escaping @MainActor (ActionInvocation) throws -> Void,
                       _ invocation: ActionInvocation) -> ActionEffect {
        let unknown = ActionWorkFailure(refusal: .notFound, reason: CloudStrings.unknownMachine(id))
        return registry.trackedWorkEffect(cancellationFailure: unknown, authorize: { [self] in await confirm(unknown) }, start: { [weak registry] in
            CloudMachineMiss.clear()
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
            return nil
        })
    }

    /// Nil once the app holds the machine; else why the run is refused.
    private func confirm(_ unknown: ActionWorkFailure) async -> ActionWorkFailure? {
        let cloud = services.cloud
        await CloudWait.firstList(loaded: { [weak cloud] in cloud?.hasLoadedCurrentMachines ?? true },
                                  signedIn: { cloud.isSignedIn }, read: { _ = await cloud.refresh() })
        if holds() { return nil }
        switch await cloud.confirmRecord(id) {
        case .live: return holds() ? nil : unknown
        case .gone: return unknown
        case .unread(let reason): return ActionWorkFailure(refusal: .unavailable, reason: reason)
        }
    }

    /// Whether the app holds the machine now, by its Cloud id or a connected one's `machine_…` resource id.
    private func holds() -> Bool {
        let machines = services.machines
        return machines.session(id) != nil || machines.cloud.contains { $0.daemon.identity?.machineResourceID?.rawValue == id }
    }
}
