import CmuxNextAccount
import CmuxNextControl
import CmuxNextRemote
import CmuxNextSettings
import Foundation

/// Verification of the server reach on the debug socket.
///
/// - `debug.server_reach {refresh?}`: the shown servers (host, name, route,
///   link and daemon state, workspace names) and the last plan; `refresh`
///   runs one read first.
/// - DEV builds only: `debug.server_reach.probe_fixture {name?, remove?}` adds a
///   server on this Mac whose socket does not exist, so its daemon's first
///   connect keeps failing as a starting daemon's does (captures of a launch's
///   connecting moment); `remove: true` closes and removes it. No account or
///   network call; the sidebar lists it until removed or the app quits.
enum ServerReachControl {
    static func methods(services: AppServices) -> [ControlMethod] {
        var methods: [ControlMethod] = [
            .async("debug.server_reach") { [weak services] call in
                guard let services else { throw ControlError(code: "unavailable", message: "no services") }
                return await MainActor.run { report(services) }
            }.withDeadline(.fixed(.seconds(40))),
        ]
        guard ControlService.isDebugBuild else { return methods }
        methods += [
            .mainActor("debug.server_reach.probe_fixture") { [weak services] call in
                guard let services else { throw ControlError(code: "unavailable", message: "no services") }
                return .value(try probeFixture(services, call.params))
            },
        ]
        return methods
    }

    /// `debug.server_reach.probe_fixture`: one fixture server whose first connect never succeeds.
    @MainActor
    private static func probeFixture(_ services: AppServices, _ params: [String: JSONValue]) throws -> JSONValue {
        let machines = services.machines
        let socket = NSTemporaryDirectory() + "cmux-probe-fixture-\(ProcessInfo.processInfo.processIdentifier).sock"
        let reach: ServerReach
        do {
            reach = try ServerReach(hostID: "host_probefixture01", installID: "inst_probefixture01",
                                    name: params["name"]?.stringValue ?? "Probe Server", route: .unix(socket))
        } catch {
            throw ControlError.invalidParams("bad fixture: \(error)")
        }
        if params["remove"]?.boolValue == true {
            machines.removeServer(reach.machineID)?.close()
            return report(services)
        }
        if machines.server(reach.machineID) == nil {
            let session = ServerMachineSession(reach: reach, binary: nil, paths: SSHPaths(root: URL(fileURLWithPath: NSTemporaryDirectory())),
                                               environment: { [:] }, localIdentity: { [machines] in machines.local.identity },
                                               mainWork: services.mainWork)
            machines.add(session)
            session.connect()
        }
        return report(services)
    }

    @MainActor
    static func report(_ services: AppServices) -> JSONValue {
        let machines = services.machines
        let servers: [JSONValue] = machines.servers.map { server in
            let header = server.sidebarMachine(machines: machines)
            let route: String = switch server.reach.route {
            case .ssh(let host): "ssh \(host.destination.description)"
            case .unix(let path): "unix \(path)"
            case .overlay(let socket): "overlay \(socket)"
            }
            return .object([
                "machine": .string(server.machineID), "host": .string(server.reach.hostID), "name": .string(server.name),
                "route": .string(route), "status": .string(String(describing: header.status)),
                "session": server.daemon.identity?.sessionID.map(JSONValue.string) ?? .null,
                "reason": server.notConnectedReason.map(JSONValue.string) ?? .null,
                "workspaces": .array(server.daemon.store.workspaces.map { .string($0.title ?? $0.name) }),
            ])
        }
        // No plan: the placed-Chief read left with the hosted Chief.
        return .object(["servers": .array(servers), "desired": .array([]), "unroutable": .array([])])
    }
}
