/// Offline machines can have no children until the first successful handshake.
/// Only intercept Classic headers and their add button. Live lists still fold normally.
@MainActor
extension SidebarMachine {
    public func classicHeader(status: String) -> SidebarMachine {
        var machine = self
        machine.isClassicCloud = true
        switch status {
        case "failed": machine.status = .failed
        case "offline": machine.status = .offline
        case "paused": machine.status = .paused
        case "ready": machine.isUnopened = true
        case "connecting": machine.status = .connecting
        default: break
        }
        return machine
    }
}

@MainActor
public struct ClassicCloudSidebarActions {
    private let model: SidebarModel

    public init(model: SidebarModel) { self.model = model }

    public func classicIntentHandler(fallback: @escaping (SidebarIntent) -> Void,
                               open: @escaping @MainActor (String, Bool) async -> Void) -> (SidebarIntent) -> Void {
        var opening = Set<MachineID>()
        return { [weak model] intent in
            guard let model else { return }
            let machine: MachineID, create: Bool
            switch intent {
            case let .toggleCollapse(.section(.machine(id))): (machine, create) = (id, false)
            case let .newWorkspace(.some(id), nil): (machine, create) = (id, true)
            default: return fallback(intent)
            }
            guard let section = model.sections.first(where: { $0.id == .machine(machine) }),
                  let header = section.machine, header.isClassicCloud else { return fallback(intent) }
            guard !model.isOnboardingLocked else { return }
            if !create, header.status == .connected, !section.nodes.isEmpty { return fallback(intent) }
            guard opening.insert(machine).inserted else { return }
            // task-owner: one open per machine in this window, through the session's bounded attach.
            Task {
                defer { opening.remove(machine) }
                await open(machine.rawValue, create)
            }
        }
    }
}
