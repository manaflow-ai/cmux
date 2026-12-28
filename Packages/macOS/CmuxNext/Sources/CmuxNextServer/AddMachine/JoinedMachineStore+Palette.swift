public import CmuxNextActions
public import CmuxNextPalette

/// The palette's pick for Check, Rotate Credential and Revoke… on a joined machine: a machine joined
/// through the hub, not a connected one (`paletteTargetSource` `joined` in the action catalog,
/// cmux-action-catalog joined_machine.rs). The pick is the invocation's target, as the row's "…"
/// menu passes it, so the same binding runs both.
extension JoinedMachineStore {
    /// A source for each of `descriptors` whose `paletteTargetSource` is `joined`, before `next`: it
    /// lists the joined machines the action can run on, the last rows first, then a fresh read.
    public func paletteTargets(_ descriptors: [ActionDescriptor], next: any PaletteTargetSource) -> any PaletteTargetSource {
        let joined = Set(descriptors.filter { $0.paletteTargetSource == "joined" }.map(\.id))
        return JoinedMachineAction.allCases.reduce(next) { next, action in
            let id = ActionID(rawValue: "machine.joined.\(action.rawValue)")
            guard joined.contains(id) else { return next }
            return RefreshingPaletteTargetSource(kind: .machine, actions: [id], initial: paletteOptions(for: action), next: next) { [weak self] in
                guard let self else { return [] }
                await refresh()
                return paletteOptions(for: action)
            }
        }
    }

    /// The joined Mac Open takes for `given`, a joined machine's id or its row's (`joined:<id>`); nil for any other id.
    public func openable(_ given: String) -> JoinedMachine? {
        let id = given.hasPrefix("joined:") ? String(given.dropFirst("joined:".count)) : given
        return machines.first { $0.id == id && $0.opensAsMac }
    }

    /// The person's online Macs with no session here yet (`opened`: the joined ids that have one), as the machine
    /// picker lists them: by row id, named for what the pick does ("Open Studio"), each saying which Mac it is
    /// (``JoinedMachine/which(among:here:)``). This Mac is left out by its joined id (`status`, as acpmux reads its join),
    /// never by its host name, which another Mac can have too; only until that is read does `hostName` stand in.
    public func openOptions(opened: Set<String>, status: JoinStatus? = nil, hostName: String = "") -> [PaletteTargetOption] {
        let own = status?.ownMachineID, here = status == nil ? Self.shortHost(hostName) : ""
        return machines.filter {
            $0.isMac && $0.opensOverHub && !opened.contains($0.id) && $0.id != own && (here.isEmpty || Self.shortHost($0.hostname ?? "") != here)
        }.map { mac in
            PaletteTargetOption(id: JoinedMachine.healthID(mac.id), title: mac.openTitle, subtitle: mac.which(among: machines, here: status?.machineIdsHere ?? []),
                                symbol: "laptopcomputer")
        }
    }

    private nonisolated static func shortHost(_ name: String) -> String { name.lowercased().split(separator: ".").first.map(String.init) ?? "" }

    /// Each joined machine `action` can run on (a revoked one only for Check), by its plain name and the end of its id.
    public func paletteOptions(for action: JoinedMachineAction) -> [PaletteTargetOption] {
        machines.filter { action.isAvailable(for: $0.state) }
            .map { PaletteTargetOption(id: $0.id, title: $0.shownName, subtitle: $0.which(among: machines, here: []), symbol: "server.rack") }
    }
}
