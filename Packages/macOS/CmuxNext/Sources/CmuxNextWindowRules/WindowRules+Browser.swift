/// The browser and remote ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); these read the replies that name a decision into Swift's own shapes.
extension WindowRules {
    public func fit(fixed: String?, asked: String?, current: String?) -> FitChange? {
        guard let reply = fitDecision(fixed: fixed, asked: asked, current: current),
              reply.decision == "set", let capability = reply.capability else { return nil }
        return FitChange(fit: reply.fit, capability: capability)
    }

    /// The fits the device menu offers on a daemon with these capabilities.
    public func menuFits(fit: Bool, fitWidth: Bool) -> [String] {
        menuFitActions(fit: fit, fitWidth: fitWidth)?.compactMap(\.fit) ?? []
    }

    public func device(_ device: String?, orientation: String?) -> Emulation? {
        guard let reply = deviceDecision(device, orientation: orientation), reply.decision == "emulate" else { return nil }
        return Emulation(device: reply.device, orientation: reply.orientation)
    }

    /// The machine a remote action acts on: an index into `machines`, else the refusal
    /// (`unknownMachine` or `noMachine`).
    public func machine(target: String?, machines: [Machine], active: String?) -> Result<Int, MachineRefusal>? {
        guard let reply = machineIndex(target: target, machines: machines, active: active) else { return nil }
        if let index = reply.index { return .success(index) }
        return .failure(reply.refusal == "unknownMachine" ? .unknownMachine : .noMachine)
    }

    public nonisolated enum MachineRefusal: Error, Sendable { case unknownMachine, noMachine }

    /// Open Terminal Here on a machine.
    public nonisolated enum TerminalHere: Equatable, Sendable {
        /// The pane's own machine with nothing asked: a new tab.
        case newSurface
        /// A remote terminal; `split` is `right`, `down`, or nil for a tab.
        case open(split: String?)
        case splitRightOrDown
    }

    public func terminalHere(direction: String?, sameMachine: Bool, cwd: Bool) -> TerminalHere? {
        guard let reply = terminalHereDecision(direction: direction, sameMachine: sameMachine, cwd: cwd) else { return nil }
        switch reply.decision {
        case "newSurface": return .newSurface
        case "open": return .open(split: reply.split)
        default: return .splitRightOrDown
        }
    }
}
