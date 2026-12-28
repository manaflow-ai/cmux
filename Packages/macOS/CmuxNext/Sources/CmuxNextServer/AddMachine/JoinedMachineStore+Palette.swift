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
    /// picker lists them: by row id, named for what the pick does ("Open Studio"). This Mac is left out by its joined id
    /// (`own`), never by its host name, which another Mac can have too; only while that id is not read does the host name
    /// (`hostName`) stand in. Rows of one name, or of this Mac's host name, say the end of their id too.
    public func openOptions(opened: Set<String>, own: String? = nil, hostName: String? = nil) -> [PaletteTargetOption] {
        let here = Set([hostName, machines.first { $0.id == own }?.hostname].compactMap { $0.map(Self.shortHost) }.filter { !$0.isEmpty })
        let namedAsHere = { (mac: JoinedMachine) in mac.hostname.map { here.contains(Self.shortHost($0)) } ?? false }
        let macs = machines.filter {
            $0.isMac && $0.opensOverHub && !opened.contains($0.id) && (own == nil ? !namedAsHere($0) : $0.id != own)
        }
        let named = Dictionary(grouping: macs) { $0.name.lowercased() }
        return macs.map { mac in
            let one = named[mac.name.lowercased()]?.count == 1 && !namedAsHere(mac)
            let subtitle = one ? mac.hostname : [mac.hostname, "…" + mac.id.suffix(6)].compactMap(\.self).joined(separator: " · ")
            return PaletteTargetOption(id: JoinedMachine.healthID(mac.id), title: mac.openTitle, subtitle: subtitle, symbol: "laptopcomputer")
        }
    }

    /// ``openOptions(opened:own:hostName:)`` for this Mac as acpmux reads its join.
    public func openOptions(opened: Set<String>, status: JoinStatus?, hostName: String) -> [PaletteTargetOption] {
        openOptions(opened: opened, own: status?.machineId, hostName: hostName)
    }

    private nonisolated static func shortHost(_ name: String) -> String { name.lowercased().split(separator: ".").first.map(String.init) ?? "" }

    /// Each joined machine `action` can run on (a revoked one only for Check), by name.
    public func paletteOptions(for action: JoinedMachineAction) -> [PaletteTargetOption] {
        machines.filter { action.isAvailable(for: $0.state) }
            .map { PaletteTargetOption(id: $0.id, title: $0.name, subtitle: $0.hostname, symbol: "server.rack") }
    }
}
