public import Foundation

extension CloudDaemon {
    /// Classic cmux.com's `/api/vm` for the person's cmux Cloud classic VMs.
    /// This keeps classic VMs on their existing Stack-authenticated API while
    /// exposing them through the same daemon transport used by NEXT Cloud.
    public static func classic(configuration: CloudConfiguration, tokens: @escaping Tokens, teamID: @escaping TeamID,
                               machineIO: CloudMachineIO?,
                               run: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)? = nil) -> CloudDaemon {
        var daemon = CloudDaemon(baseURL: configuration.authWebOrigin, tokens: tokens, teamID: teamID, appVersion: "cmux-next",
                                 sendsStackSession: true, buildSpace: configuration.buildSpace)
        daemon.machineIO = machineIO
        daemon.daemonCall = run
        return daemon
    }

    typealias Session = (access: String, refresh: String)

    /// Classic's API also reads the Stack refresh token; no other call carries it.
    func classicSession(_ session: Session, auth: String, call: String) -> [String: any Sendable] {
        sendsStackSession && auth == "stack" && call == "classic.vm" ? ["refresh": session.refresh] : [:]
    }
}
