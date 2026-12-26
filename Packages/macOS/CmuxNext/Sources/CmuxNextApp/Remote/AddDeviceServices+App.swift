import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextServer
import Foundation

/// Add Device in the app (plans/cmux-next/add-device-DESIGN.md): the list from the bundled
/// cmux-tui, and the hand-offs to the Add Machine and Add Server cards, so the enroll and the
/// approval each stay one flow. Every add or remove reads the device list again.
extension AddDeviceServices {
    static func app(_ services: AppServices) -> AddDeviceServices {
        AddDeviceServices(
            list: { [weak services] in
                #if DEBUG
                if let fixture = services?.debugFixtures.addDevice { return fixture.devices }
                #endif
                return await services?.devices.read()
            },
            addComputer: { [weak services] address, name in
                guard let services else { return }
                let card = services.addMachine
                card.add(destination: address, name: name, over: NSApp.mainWindow)
                // task-owner: ends with the enroll this click started
                Task { @MainActor [weak services] in _ = await card.finished(); await services?.devices.refresh() }
            },
            addByName: { [weak services] in _ = services?.registry.perform("machine.add") },
            enterCode: { [weak services] in _ = services?.registry.perform("server.addServer") },
            // Signed out, New Cloud Machine is refused: sign-in starts instead (the agent pane's same fallback).
            newCloudMachine: { [weak services] in
                _ = services?.registry.perform("newCloudMachine")
            },
            copy: { CloudPresenter.copy($0) },
            installTailscale: { if let url = URL(string: "https://tailscale.com/download/mac") { NSWorkspace.shared.openInBackground(url) } },
            // The default way (the pair code signed in, the line signed out), with no Labs switch.
            machineJoin: { [weak services] in
                guard let services else { return nil }
                #if DEBUG
                if let fixture = services.debugFixtures.addDevice?.join { return fixture }
                #endif
                return MachineJoinService.app(services)
            },
            // The line carries a single-use token: marked concealed and transient (nspasteboard.org) so
            // clipboard managers do not keep it.
            copyConcealed: { line in
                SystemPasswordPasteboard().write(line, markers: [ConcealedPasteboard.concealedType, ConcealedPasteboard.transientType])
            },
            signIn: { [weak services] in _ = services?.registry.perform("palette.auth.signIn") },
            // Signed in, the "Any machine" way hands off to Pair Another Machine (the invite code);
            // signed out it keeps the ticket line.
            pairAnotherMachine: { [weak services] in
                guard let services, services.cloud.auth.isSignedIn else { return nil }
                return { [weak services] in _ = services?.registry.perform("server.pairAnotherMachine") }
            })
    }
}

extension DeviceDirectory {
    static func app(_ services: AppServices) -> DeviceDirectory {
        let cli = SSHService.bundledCLI?.onPlatform(of: services.environment.terminalEnvironment)
        return DeviceDirectory(run: { await cli?.json($0, label: "device") },
                               removePhone: { [weak services] in await services?.iphone.removePhone(id: $0) },
                               setFullAccess: { [weak services] id, on in
                                   guard let services, let environment = QuitAgents.environment(services),
                                         let line = await AcpmuxPersonLine.open(environment) else { return false }
                                   defer { line.close() }
                                   // acpmux refuses an on from a connection that is not the person.
                                   if on, !line.isPerson { return false }
                                   return await line.call("_acpmux/pair_set", ["id": id, "fullAccess": on]) != nil
                               },
                               // A removed peer's SSH machine leaves the sidebar too (HQ #4877 break 8).
                               peerRemoved: { [weak services] peer in await services?.ssh.forgetMachines(reachingPeer: peer) })
    }
}

extension PairingTicketsModel {
    static func app(_ services: AppServices) -> PairingTicketsModel {
        let session = AcpmuxPersonSession()
        return PairingTicketsModel(services: PairingTicketsServices(call: { [weak services] method, params in
            guard let environment = services.flatMap(QuitAgents.environment) else { return nil }
            return await session.call(environment, method: method, params: params, enrolling: true)
        }, copyConcealed: { [weak services] line in if let services { AddDeviceServices.app(services).copyConcealed(line) } }, revoked: { [weak services] in await services?.devices.refresh() }))
    }
}

/// The one-line join in the app (Add Device's default way): each call is one short run of the bundled
/// `cmux` CLI (`machine add|list|doctor`), handed the signed-in account's cmux access token on stdin
/// (`--cloud-token-stdin`), never in argv, the environment or a log. The card shows the app's own
/// words for a failure, never the CLI's stderr.
extension MachineJoinService {
    static func app(_ services: AppServices) -> MachineJoinService {
        let cli = SSHService.bundledCLI?.onPlatform(of: services.environment.terminalEnvironment)
        let auth = services.cloud.auth
        let identity = services.cloud.installIdentity
        // A cmux access token for the active team: the platform's machine routes refuse the session's.
        let token: @Sendable () async -> String? = { @MainActor in await auth.machineRoutesToken(identity: identity) }
        // A signed-in hub command whose exit status is the whole answer (revoke, rotate, remove).
        let succeeds: @Sendable ([String]) async -> Bool = { args in
            guard let cli, let access = await token(),
                  let run = await cli.run(args + ["--json", "--cloud-token-stdin"], secret: access, label: args.prefix(2).joined(separator: " "))
            else { return false }
            return run.status == 0
        }
        let machines = services.machines
        // Every list read feeds the Machines section too, on the store's ticket (a read behind a newer one feeds nothing).
        let beginRead = { @MainActor [weak services] () -> Int? in services?.joinedMachines.beginRead() }
        let store = { @MainActor [weak services] (rows: [JoinedMachine], ticket: Int?) in
            if let ticket { services?.joinedMachines.finishRead(rows, ticket: ticket) }
        }
        return MachineJoinService(
            mint: { name in
                guard let cli else { return .failure(.failed) }
                guard let access = await token() else { return .failure(.signedOut) }
                let arguments = ["machine", "add", "--json", "--no-wait", "--cloud-token-stdin"] + (name.map { ["--name", $0] } ?? [])
                guard let run = await cli.run(arguments, secret: access, label: "machine add") else { return .failure(.failed) }
                if run.status == 0 { return JoinLine.decode(Data(run.stdout.utf8)).map(Result.success) ?? .failure(.failed) }
                return .failure(Self.unavailable(run) ? .unavailable : .failed)
            },
            list: {
                let ticket = await beginRead()
                guard let cli, let access = await token(),
                      let run = await cli.run(["machine", "list", "--json", "--cloud-token-stdin"], secret: access, label: "machine list"),
                      run.status == 0, let rows = JoinedMachine.list(from: Data(run.stdout.utf8)) else { return nil }
                await store(rows, ticket)
                return rows
            },
            doctor: { id in
                guard let cli, let access = await token(),
                      let run = await cli.run(["machine", "doctor", id, "--json", "--cloud-token-stdin"], secret: access,
                                              deadline: .seconds(30), label: "machine doctor") else { return [] }
                return MachineJoinService.steps(run.stdout)
            },
            // A machine connecting or leaving is the mesh change the app sees; the first value
            // (the list as it is now) is not a change.
            meshChanges: {
                // A change only asks for one list read, so a backlog collapses to the newest signal.
                AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                    // task-owner: ends when the card's watch stops (the stream's termination cancels it).
                    let follow = Task { @MainActor in
                        var first = true
                        for await _ in ObservationStream({ machines.daemons.map(\.machineID) }) {
                            if first { first = false; continue }
                            continuation.yield()
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in follow.cancel() }
                }
            },
            revoke: { id in await succeeds(["machine", "revoke", id, "--yes"]) },
            // Its output may carry the new credential: only the status is read.
            rotate: { id in await succeeds(["machine", "rotate", id]) },
            remove: { id in await succeeds(["device", "remove", "joined:\(id)", "--yes"]) })
    }

    /// The platform does not serve the join here (404 `machine.not_found`), or this cmux has no
    /// `machine add` mint yet (an unknown flag).
    private nonisolated static func unavailable(_ run: SSHProcessResult) -> Bool {
        let text = run.stderr.lowercased()
        return text.contains("not_found") || text.contains("404") || text.contains("unexpected argument") || text.contains("unknown")
    }
}
