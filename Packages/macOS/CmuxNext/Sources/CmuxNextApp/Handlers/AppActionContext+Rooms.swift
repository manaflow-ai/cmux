import CmuxNextActions
import CmuxNextDaemon
import CmuxNextWindowRules
import Foundation

/// Target resolution for room handlers. Rooms live on the local daemon.
extension AppActionContext {
    var roomStore: DaemonStore { services.machines.local.store }

    func requireRooms() throws {
        guard services.machines.local.supports(DaemonCapability.profiles.rawValue) else {
            throw ActionFailure(message: services.machines.local.missingCapabilityMessage(DaemonCapability.profiles.rawValue))
        }
    }

    /// The targeted room (target, `room` argument), else the active
    /// window's room.
    func room(_ invocation: ActionInvocation) throws -> ProfileModel {
        if let target = invocation.target, target.kind == .profile { return try room(named: target.id) }
        if let room = try optionalRoom(invocation["space"]) { return room }
        let current = activeWindow?.state.profileID ?? .defaultProfile
        guard let room = roomStore.profile(current) else { throw ActionFailure.invalidTarget(RoomStrings.noRoom(current.rawValue)) }
        return room
    }

    /// The room an argument names: a target, an id, or a name (the CLI
    /// accepts `--arg room=Work`). Nil when the argument is absent.
    func optionalRoom(_ value: ActionValue?) throws -> ProfileModel? {
        guard let value else { return nil }
        if let target = value.targetValue { return try room(named: target.id) }
        guard let text = value.stringValue, !text.isEmpty else { return nil }
        return try room(named: text)
    }

    /// By id, else by name folded for case and diacritics (the folding is Foundation's; the lookup
    /// is cmux-window-rules `targets::named`).
    /// A name two instances share (each separate window's first space is Space 1) finds the acting window's own first
    /// (`SpaceInstances`); an id finds its space in any instance.
    private func room(named text: String) throws -> ProfileModel {
        let listed = Set(services.windows.listedSpaces().map(\.rawValue)), all = roomStore.profiles
        let rooms = listed.count == all.count ? all : all.filter { listed.contains($0.id.rawValue) } + all.filter { !listed.contains($0.id.rawValue) }
        let fold = { (name: String) in name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let candidates = rooms.map { WindowRules.Named(id: $0.id.rawValue, folded: fold($0.name)) }
        guard let index = WindowRules().named(text, folded: fold(text), among: candidates), rooms.indices.contains(index) else {
            throw ActionFailure.notFound(RoomStrings.noRoom(text))
        }
        return rooms[index]
    }
}
