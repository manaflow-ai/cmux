import CmuxNextAgentUpdates; import CmuxNextDaemon; import CmuxNextDaemonService; import CmuxNextSettings

extension AgentCLIUpdateActions {
    convenience init(services: AppServices) { self.init(daemons: .init(active: { [weak services] in services?.activeDaemon }, all: { [weak services] in services?.machines.daemons ?? [] }, machine: { [weak services] in services?.machines.daemon(machine: $0) },
        never: { [weak services] in MachineRegistry.isCloudMachineID($0.machineID) ? AgentHarnessStrings.notOnCloud(services?.machines.machineName($0.machineID) ?? $0.machineID) : nil }), unsupported: { AgentHarnessStrings.unsupported }, nothingToUpdate: { AgentHarnessStrings.nothingToUpdate }, stillUpdating: { AgentHarnessStrings.stillUpdating($0) }, personOnlyMessage: { RefusalStrings.personOnlyFromPage }, describeError: RefusalStrings.describe, localMachine: MachineRegistry.localID) }
    static func toSettings(_ v: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue { switch v { case .null: .null; case .bool(let b): .bool(b); case .number(let n): .number(n); case .string(let s): .string(s); case .array(let a): .array(a.map(toSettings)); case .object(let o): .object(o.mapValues(toSettings)) } }
    static func fromSettings(_ v: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue { switch v { case .null: .null; case .bool(let b): .bool(b); case .number(let n): .number(n); case .string(let s): .string(s); case .array(let a): .array(a.map(fromSettings)); case .object(let o): .object(o.mapValues(fromSettings)) } }
}
