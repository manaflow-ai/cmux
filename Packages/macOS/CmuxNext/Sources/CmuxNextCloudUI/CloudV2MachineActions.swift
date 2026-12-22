public import CmuxNextActions
public import CmuxNextAgentPane
public import CmuxNextCloud
import CmuxNextDaemonService
public import Foundation

/// New Cloud Machine (`newCloudMachine`, Shift-Cmd-Y) and New Cloud Workspace (`newCloudWorkspace`, Cmd-Y) bound to
/// Cloud v2 (``CloudV2MachineFlow``). The App hands what only it has: the control plane's calls, the person's yes,
/// toasts and the workspace that opens; everything else is here.
@MainActor
public struct CloudV2MachineActions {
    /// The control plane's machine routes as the signed-in person.
    public var api: () -> CloudV2MachineAPI
    /// Settings > Cloud > Default Machine Size.
    public var defaultSize: () -> String?
    /// Shows the money confirmation only the person answers (its body); true for their Create.
    public var confirm: (String) async -> Bool
    /// A result toast (title, body).
    public var show: (String, String) -> Void
    /// The run's failure text for an error of the control plane's transport.
    public var errorText: (any Error) -> String
    /// Every page reads the machine list again.
    public var listChanged: () -> Void
    /// Opens New Cloud Workspace's workspace with `seed` as its first chat; false with no window to open it in.
    public var openWorkspace: (ActionInvocation, AgentPaneSeedSource) -> Bool
    public var log: (String) -> Void

    public init(api: @escaping () -> CloudV2MachineAPI, defaultSize: @escaping () -> String?, confirm: @escaping (String) async -> Bool,
                show: @escaping (String, String) -> Void, errorText: @escaping (any Error) -> String,
                listChanged: @escaping () -> Void, openWorkspace: @escaping (ActionInvocation, AgentPaneSeedSource) -> Bool, log: @escaping (String) -> Void) {
        (self.api, self.defaultSize, self.confirm, self.show) = (api, defaultSize, confirm, show)
        (self.errorText, self.listChanged, self.openWorkspace, self.log) = (errorText, listChanged, openWorkspace, log)
    }

    /// Binds both actions, unavailable while `unavailable` says why (signed out, Cloud off). The control plane decides
    /// the machine, so each run's work is a result the registry tracks and reports when it fails (``ActionEffect/applied(result:)``).
    public func bind(into registry: ActionRegistry, unavailable: @escaping @MainActor () -> String?) {
        let actions = self
        _ = registry.bindEffect("newCloudMachine", unavailable: unavailable, effect: { invocation in
            let asked: CloudV2MachineFlow.Request
            do { asked = try CloudV2MachineFlow.request(invocation, defaultSize: actions.defaultSize()) } catch {
                return .refused(String(describing: error))
            }
            let flow = CloudV2MachineFlow(api: actions.api())
            return .applied(result: {
                do { return .success(CloudV2MachineFlow.result(try await actions.create(asked, flow, invocation))) } catch {
                    return .failure(actions.failed("new cloud machine", error))
                }
            })
        })
        _ = registry.bindEffect("newCloudWorkspace", unavailable: unavailable, effect: { invocation in
            let target = invocation.target.flatMap { $0.kind == .machine ? $0.id : nil }
            let flow = CloudV2MachineFlow(api: actions.api())
            return .applied(result: {
                do {
                    let found = try await flow.existing(target: target)
                    let machine: CloudV2Machine
                    if let found { machine = found } else {
                        let asked = try CloudV2MachineFlow.request(invocation, defaultSize: actions.defaultSize())
                        machine = try await actions.create(asked, flow, invocation)
                    }
                    let seed = AgentPaneSeedSource(AgentPaneSeed.picksCloud(machine: machine.id, name: machine.name))
                    guard actions.openWorkspace(invocation, seed) else { throw CloudV2MachineFlow.Refused(CloudStrings.newWorkspaceNoWindow) }
                    return .success(CloudV2MachineFlow.result(machine, created: found == nil))
                } catch { return .failure(actions.failed("new cloud workspace", error)) }
            })
        })
    }

    /// Whether a create may go on: the person's own run always; another (an agent, a script, a page) once the person
    /// clicks Create in the confirmation, which names the size and the name asked for.
    func approved(_ asked: CloudV2MachineFlow.Request, _ invocation: ActionInvocation) async -> Bool {
        if (ActionRunScope.current?.origin ?? invocation.origin) == .user, invocation.isPersonsOwnRun { return true }
        var lines = [CloudStrings.createRequestDetail]
        if let shape = CloudV2Machine(id: "", name: "", size: asked.size, state: "").shape {
            lines.append(CloudStrings.createConfirmSize(cpu: shape.cpu, memoryGB: shape.memoryMb / 1024, diskGB: shape.diskMb / 1024))
        }
        if let name = asked.name { lines.append(CloudStrings.createConfirmName(name)) }
        return await confirm(lines.joined(separator: "\n"))
    }

    /// The create, after the person's yes: progress, then the result and a fresh machine list.
    func create(_ asked: CloudV2MachineFlow.Request, _ flow: CloudV2MachineFlow, _ invocation: ActionInvocation) async throws -> CloudV2Machine {
        guard await approved(asked, invocation) else { throw CloudV2MachineFlow.Refused(CloudStrings.createDeclined) }
        show(CloudV2MachineFlow.creating, "")
        let machine = try await flow.create(asked)
        listChanged()
        show(CloudV2MachineFlow.createdTitle, CloudV2MachineFlow.createdBody(machine.name))
        return machine
    }

    /// A failed create or open, logged, as the run's failure (the registry shows it when no caller awaits the run).
    func failed(_ label: String, _ error: any Error) -> ActionWorkFailure {
        log("\(label) failed: \(String(describing: error))")
        let refused: CloudV2MachineFlow.Refused? = (error as? CloudV2MachineAPI.Refusal)?.signedOut == true
            ? CloudV2MachineFlow.Refused(CloudStrings.signInFirst) : error as? CloudV2MachineFlow.Refused
        if let refused { return ActionWorkFailure(refusal: refused.notFound ? .notFound : .unavailable, reason: refused.reason) }
        return ActionWorkFailure(refusal: .unavailable, reason: errorText(error))
    }
}

extension AgentPaneCloudMachines.Machine {
    /// A Cloud v2 machine as a row of the machine list: its stage in the list's words, its size's shape.
    public init(v2 machine: CloudV2Machine) {
        let shape = machine.shape
        self.init(id: machine.id, name: machine.name, stage: machine.stage ?? "failed",
                  size: shape.map { Size(cpu: $0.cpu, memoryMb: $0.memoryMb, diskMb: $0.diskMb) }, provider: .cloudV2)
    }
}

extension CloudV2MachineAPI {
    /// The active team's machines as the signed-in person, through the daemon's account route (``CloudAccountAPI``);
    /// a create may take 60 s.
    @MainActor public init(auth: CloudAuth, configuration: CloudConfiguration) {
        let api = CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL()), buildSpace: configuration.buildSpace,
                                  bearer: { try await auth.tokens().access }, team: { try await auth.accessTokenTeam(requested: nil) },
                                  timeout: .seconds(60), machineIO: auth.machineIO)
        self.init { try await api.send($0, $1, body: $2) }
    }
}
