public import CmuxNextDaemon
import Foundation

nonisolated extension RemoteLayerCmuxHandover {
    /// The handover a running app uses. `link`: the app's connection to its local terminal daemon, which is told each
    /// helper's level (`credential.mint {helper, access, name}`; only the verified app may) and names the helper in
    /// the credential it answers. `terminal`: the variables every terminal of this app gets (which socket, build and
    /// tag the bundled `cmux` talks to). `cli`: the bundled `cmux`.
    ///
    /// The credential goes to the helper's process and nowhere else: it is not stored, logged or reported.
    public static func make(link: CloudAPIDaemonLink, terminal: [String: String], cli: String?) -> Self {
        make(paths: {
            guard let socket = terminal["CMUX_SOCKET_PATH"] else { return nil }
            var env = terminal
            if let daemon = await link.connection?.readyLocalSocketPath { env["CMUX_TUI_SOCKET"] = daemon }
            return RemoteLayerCmuxFacts(socket: socket, cli: cli, env: env)
        }, credential: { key, name, access in
            guard let connection = link.connection else { return nil }
            let params: [String: JSONValue] = ["helper": .string(key), "name": .string(name), "access": .string(access)]
            let answer = try? await ResourceRelayClient(connection: connection)
                .send(operation: "credential.mint", params: params, idempotencyKey: nil)
            guard case .object(let fields)? = answer, case .string(let credential)? = fields["credential"] else { return nil }
            return credential
        })
    }
}
