import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextRemote
import Foundation

/// The sessions the control socket names (plans/cmux-next/data-model.md
/// 1.1 and 1.3): the home session (the local daemon) and every remote one,
/// with the unique qualifier that prefixes a remote session's object ids.
@MainActor
enum ControlSessions {
    /// The stable key of `daemon`'s session: its `registry_id`, or the App
    /// machine id until the daemon reported one.
    static func key(_ daemon: DaemonService) -> String {
        daemon.identity?.sessionID ?? "machine:\(daemon.machineID)"
    }

    static func sessions(machines: MachineRegistry) -> [ControlSessionInfo] {
        let count = 1 + machines.cloud.count + machines.ssh.count + machines.servers.count
        var sessions: [ControlSessionInfo] = []
        var candidates: [ControlSessionNaming.Candidate] = []
        sessions.reserveCapacity(count)
        candidates.reserveCapacity(count)
        machines.forEachDaemon { daemon in
            let id = key(daemon)
            let name = machineName(daemon, machines: machines)
            candidates.append(.init(id: id, name: ControlSessionNaming.shared.qualifierName(
                machine: name, session: sessionLabel(daemon), defaultSessionNames: defaultSessionNames)))
            sessions.append(.init(
                id: id, qualifier: id, machineID: daemon.machineID, machineName: name,
                sessionName: daemon.identity?.session, isHome: daemon.isLocal, state: daemon.store.connectionState.controlSessionState,
                transport: transport(daemon, machines: machines)))
        }
        ControlSessionNaming.shared.assignQualifiers(to: &sessions, candidates: candidates)
        return sessions
    }

    /// The session name a qualifier shows: the daemon's own, except for this
    /// app's home session when the session is named by the build key
    /// (`cmux-app--<key hash>`, per-build isolation S3), which shows the
    /// build's bundle name (`cmux DEV`, `cmux STAGING x1`) or tag instead. The
    /// hash stays in the session id and `session_name`.
    static func sessionLabel(_ daemon: DaemonService) -> String? {
        let session = daemon.identity?.session
        guard daemon.isLocal, let home = homeSessionLabel, session == home.session else { return session }
        return home.label
    }

    /// This build's key-named app session and the label it shows; nil when
    /// the build keeps a tag or channel session name.
    static let homeSessionLabel: (session: String, label: String)? = {
        let build = LaunchIdentity.current().build
        guard !build.keepsAppNames, let session = build.appSession else { return nil }
        let bundleName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)?
            .trimmingCharacters(in: .whitespaces)
        guard let label = bundleName.flatMap({ $0.isEmpty ? nil : $0 }) ?? build.tag else { return nil }
        return (session, label)
    }()

    static func transport(_ daemon: DaemonService, machines: MachineRegistry) -> String {
        if daemon.isLocal { return "local" }
        if machines.sshSession(daemon.machineID) != nil { return "ssh" }
        return machines.server(daemon.machineID) != nil ? "server" : "cloud"
    }

    /// Session names that add nothing to a machine's name.
    static let defaultSessionNames: Set<String> = Set([RemoteSessionName.defaultName, "cmux-app"]
        + DaemonLauncher.channelBundleIDs.compactMap { try? DaemonLauncher.sessionName(tag: $0.1) })

    /// The host name the daemon reports, else the App's name for a remote
    /// machine (SSH label, Cloud title).
    static func machineName(_ daemon: DaemonService, machines: MachineRegistry) -> String? {
        daemon.identity?.machineName ?? machines.machineName(daemon.machineID)
    }
}
