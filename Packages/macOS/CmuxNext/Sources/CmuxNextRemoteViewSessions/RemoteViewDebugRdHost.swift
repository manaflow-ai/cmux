#if DEBUG
import CmuxNextRemoteBrowser
import CmuxNextRemoteView
public import Foundation
import os

nonisolated private let debugRdHostLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-view.debug-host")

/// Development builds only (cx-wb5.75): a real `cmux.rd/1` desktop host on
/// this Mac's loopback, such as an SSH tunnel to a Linux `cmux-rd host`.
/// Opt-in by environment (`CMUX_NEXT_` names: the app unsets other inherited
/// `CMUX*` variables at launch, LaunchIdentity), read when a `remote_view` tab for a loopback host
/// (`local`, `localhost`, 127.0.0.0/8) connects; the host `mock` stays the
/// test desktop and without the environment nothing changes:
/// - `CMUX_NEXT_RD_DEBUG_PORT`: the loopback port the host (or tunnel) listens on.
/// - `CMUX_NEXT_RD_DEBUG_TOKEN_FILE`: a file only this user can read with the
///   host's 64-hex session token on its first line (the value the host got
///   on `--token-fd`). The token goes only into the rd hello.
/// - `CMUX_NEXT_RD_DEBUG_USER` (optional): the hello's user, the host's
///   `--owner`; this Mac's user name by default.
/// The hello offers the upstream media caps, so a host with a sink (for
/// example `--upstream-record DIR`) enables the share buttons. Every
/// loopback record host (`local`, `localhost`, any 127.x address) connects to
/// 127.0.0.1 at `CMUX_NEXT_RD_DEBUG_PORT`. The token goes to whatever listens on
/// that port, including another local user's process that took it first:
/// acceptable for development builds only.
public struct RemoteViewDebugRdHost {
    let endpoint: RemoteRdLoopbackEndpoint
    let tokenFile: RemoteBrowserSecretFile
    let user: String

    /// Nil unless both variables are set and the port is a valid loopback port.
    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let portText = environment["CMUX_NEXT_RD_DEBUG_PORT"], let port = UInt16(portText),
              let endpoint = RemoteRdLoopbackEndpoint(port: port),
              let path = environment["CMUX_NEXT_RD_DEBUG_TOKEN_FILE"], !path.isEmpty else { return nil }
        self.endpoint = endpoint
        tokenFile = RemoteBrowserSecretFile(path: path)
        user = environment["CMUX_NEXT_RD_DEBUG_USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
    }

    /// A transport for `record`'s desktop, not yet connected. Nil when the
    /// token file is unusable (logged) or the Rust core cannot allocate.
    func transport(for record: RemoteViewTabRecord) -> RemoteRdStreamTransport? {
        let token: String
        do {
            token = try tokenFile.read()
        } catch {
            let path = tokenFile.path
            let description = String(describing: error)
            debugRdHostLogger.error("CMUX_NEXT_RD_DEBUG_TOKEN_FILE \(path, privacy: .private) unusable: \(description, privacy: .private)")
            return nil
        }
        let hello = RemoteRdHello(
            user: user, install: "cmux-next-debug-\(ProcessInfo.processInfo.processIdentifier)",
            token: token, caps: Self.upstreamCaps
        )
        return RemoteRdStreamTransport(
            endpoint: endpoint, hello: hello, startKey: UUID().uuidString, control: record.mode == .control
        )
    }

    /// Why this process has no usable debug host, or nil when it has one
    /// (`debug.remote_view` state; the token itself is never shown).
    public static func problem(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let portText = environment["CMUX_NEXT_RD_DEBUG_PORT"] else { return "CMUX_NEXT_RD_DEBUG_PORT is not set" }
        guard let port = UInt16(portText), RemoteRdLoopbackEndpoint(port: port) != nil else {
            return "CMUX_NEXT_RD_DEBUG_PORT \(portText) is not a port from 1024 to 65535"
        }
        guard let path = environment["CMUX_NEXT_RD_DEBUG_TOKEN_FILE"], !path.isEmpty else { return "CMUX_NEXT_RD_DEBUG_TOKEN_FILE is not set" }
        do {
            _ = try RemoteBrowserSecretFile(path: path).read()
        } catch {
            return "CMUX_NEXT_RD_DEBUG_TOKEN_FILE \(path): \(error)"
        }
        return nil
    }

    /// The rd caps that let the viewer send its microphone, camera or screen (rd change C4),
    /// and `cursor`: a host that has it sends its cursor as metadata, not in the picture.
    static let upstreamCaps = ["up_media", "stream.open", RemoteRdHello.cursorCap]
}
#endif
