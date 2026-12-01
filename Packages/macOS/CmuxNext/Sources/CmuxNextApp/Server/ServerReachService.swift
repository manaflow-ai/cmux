import AppKit
import CmuxNextCompat
import CmuxNextDaemon

import CmuxNextRemote
import CmuxNextServer
import Foundation
import Observation
import os
import CmuxNextWakeups

/// Paired servers in the sidebar (plans/cmux-next/server-reach.md): a joined Mac opened on its route
/// (``openSignedIn(_:joined:)``) joins `MachineRegistry` as a `server` machine. The read of placed
/// Chiefs (`chief.list`, `team.hosts.list`) left with the hosted Chief: no server is added from it.
///
/// Sessions the registry holds (recorded by `SessionRegistrar` after the
/// first connect) come back at launch before the first read, so an offline
/// server shows as unreachable at once; connecting never blocks the UI.
@MainActor
final class ServerReachService {
    private let machines: MachineRegistry
    /// The app's main-thread scheduler (from the composition root): every server's event batches run on it.
    private let mainWork: MainWorkScheduler
    /// The signed-in user's id, or nil when signed out (observed).
    private let signedInUser: @MainActor () -> String?
    private let paths: SSHPaths
    private let binary: URL?
    /// The app's own bundled `cmux` (overlay bridge and link reads).
    private let cli: URL?
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.server-reach")
    private var observers: [Task<Void, Never>] = []
    /// Hosts removed in this run, so a stale registry echo does not bring them back.
    private var removed: Set<String> = []
    /// Set while an administrator turned remote hosts off: no server connects.
    private(set) var policyDisabled = false
    /// Joined Macs opened on their acpmux route (``openSignedIn(_:joined:)``), kept across reads.
    let signedIn = SignedInMachineRoutes()

    init(machines: MachineRegistry, mainWork: MainWorkScheduler, signedInUser: @escaping @MainActor () -> String?, paths: SSHPaths,
         binary: URL?, cli: URL? = nil) {
        self.cli = cli
        self.machines = machines
        self.mainWork = mainWork
        self.signedInUser = signedInUser
        self.paths = paths
        self.binary = binary
    }

    func start() {
        let machines = machines, signedInUser = signedInUser
        observers.append(Task { [weak self] in
            var previous: String?
            for await user in ObservationStream({ signedInUser() }) {
                guard let self else { return }
                // Servers belong to the account: any change of user closes them.
                if previous != nil, user != previous {
                    self.closeAll()
                }
                previous = user
                if user != nil { self.restore(self.currentRecords()) }
            }
        })
        observers.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                guard let self, !self.policyDisabled else { continue }
                for server in self.machines.servers where server.autoConnect { server.wake() }
            }
        })
        observers.append(Task { [weak self] in
            for await records in ObservationStream({ () -> [SessionRecord] in
                let store = machines.local.store
                return store.personal.isLoaded && !store.isProvisional ? store.personal.sessions : []
            }) {
                self?.restore(records)
            }
        })
        // A server on this Mac connects only once the home daemon's identity
        // is known, so the admit check can refuse a route back to it.
        observers.append(Task { [weak self] in
            for await known in ObservationStream({ machines.local.identity != nil }) where known {
                guard let self, !self.policyDisabled else { continue }
                for server in self.machines.servers where server.autoConnect { server.connect() }
            }
        })
    }

    /// Turning remote hosts off disconnects every server (they stay listed
    /// and connect again when the policy allows).
    func applyPolicy(disabled: Bool) {
        guard disabled != policyDisabled else { return }
        policyDisabled = disabled
        for server in machines.servers {
            server.daemon.policyBlock.set(disabled)
            if disabled { server.disconnect() } else if server.autoConnect { server.connect() }
        }
    }

    private func currentRecords() -> [SessionRecord] {
        let store = machines.local.store
        return store.personal.isLoaded && !store.isProvisional ? store.personal.sessions : []
    }

    func stop() {
        for observer in observers { observer.cancel() }
        observers.removeAll()
        for server in machines.servers { server.close() }
    }

    /// The read of placed Chiefs and paired hosts left with the hosted Chief: nothing to re-read.
    func refresh() {}

    /// Replaces a shown server's session with one on its new route; the
    /// registry record (same session) stays.
    private func reroute(_ reach: ServerReach) {
        guard let old = machines.removeServer(reach.machineID) else { return }
        let connect = old.autoConnect
        old.close()
        logger.info("server \(reach.name, privacy: .public) re-routed")
        add(reach, connect: connect)
    }

    /// A joined Mac whose person allowed this account's other Macs, on its acpmux route
    /// (``SignedInMachineDial``): shown and connected now, kept until the account changes; false signed out.
    func openSignedIn(_ reach: ServerReach, joined: String) -> Bool {
        guard signedInUser() != nil else { return false }
        signedIn.record(reach, joined: joined)
        removed.remove(reach.hostID)
        guard let shown = machines.server(reach.machineID) else {
            add(reach, connect: true)
            return true
        }
        if shown.reach != reach { reroute(reach) } else if !policyDisabled { shown.connect() }
        return true
    }

    /// Restores servers the registry holds that this run has not seen.
    func restore(_ records: [SessionRecord]) {
        guard signedInUser() != nil else { return }
        for record in records {
            guard let fields = record.transport.flatMap(SSHService.fields), let reach = ServerReach(transportFields: fields),
                  !removed.contains(reach.hostID), machines.server(reach.machineID) == nil else { continue }
            // A `unix` record was this Mac's own placed Chief brain (the hosted Chief's): none restores.
            if case .unix = reach.route { continue }
            add(reach, connect: fields["connect"] != "false")
        }
    }

    private func add(_ reach: ServerReach, connect: Bool) {
        guard machines.server(reach.machineID) == nil else { return }
        let session = ServerMachineSession(reach: reach, binary: binary, paths: paths, environment: SSHService.environment,
                                           localIdentity: { [machines] in machines.local.identity }, cli: cli,
                                           mainWork: mainWork)
        session.daemon.workTracker = machines.local.workTracker
        session.daemon.onPaneNotReady = machines.local.onPaneNotReady
        session.daemon.paneNotReadyText = machines.local.paneNotReadyText
        machines.add(session)
        logger.info("server \(reach.name, privacy: .public) (\(reach.hostID, privacy: .public)) added")
        session.autoConnect = connect
        if policyDisabled || machines.isFeatureDisabled(.remoteHosts) {
            session.daemon.policyBlock.set(policyDisabled)
        } else if connect {
            session.connect()
        }
    }

    /// Closes the server's session and removes it, with its registry record
    /// and personal organization, from the home session.
    private func remove(_ machineID: String) async {
        guard let session = machines.removeServer(machineID) else { return }
        removed.insert(session.reach.hostID)
        // Forget only this server's own record: the one whose transport names
        // its host; the daemon's identity counts only when it is that record.
        let reported = session.daemon.identity?.sessionID
        let sessionID = recordID(for: session.reach) ?? reported.flatMap { id in
            machines.local.store.personal.session(id) == nil ? nil : id
        }
        session.close()
        logger.info("server \(session.reach.name, privacy: .public) removed")
        guard let sessionID, sessionID != machines.local.identity?.sessionID, machines.local.supports(DaemonCapability.profiles.rawValue), let home = machines.local.connection else { return }
        do {
            _ = try await home.forgetSession(sessionID, force: true)
        } catch {
            logger.error("forget-session \(sessionID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Sign-out: the servers belong to the account; their records stay for
    /// the next sign-in's read to keep or forget.
    private func closeAll() {
        signedIn.clear()
        for session in machines.servers {
            session.close()
            _ = machines.removeServer(session.machineID)
        }
    }

    private func recordID(for reach: ServerReach) -> String? {
        machines.local.store.personal.sessions.first { record in
            record.transport.flatMap(SSHService.fields).flatMap(ServerReach.init(transportFields:))?.hostID == reach.hostID
        }?.id
    }

    /// The registry transport for `session`: the reach plus whether it connects at launch.
    static func transport(_ session: ServerMachineSession) -> JSONValue {
        var fields = session.reach.transportFields.mapValues(JSONValue.string)
        fields["connect"] = .string(session.autoConnect ? "true" : "false")
        return .object(fields)
    }
}
