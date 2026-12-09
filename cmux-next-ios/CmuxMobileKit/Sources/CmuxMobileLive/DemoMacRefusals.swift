#if DEBUG
import Foundation

/// The Mac's refusals of this iPhone's agent chats, as its bytes, for the `agent-refused-*` demo
/// scenes (MacRefusalCopyUITests). Only the live code reads them: a start's answer goes through
/// the app-tab start's own quiet retry and reading (``LiveWorkspaceCreationBackend/startAppTab``
/// does the same two steps), so a frame shows what the phone says, never words the scene made up.
@MainActor
public enum DemoMacRefusals {
    /// The Mac's English for each reason, as its daemon, mobile host or acpmux sends it.
    nonisolated public static func english(_ reason: String) -> String {
        switch reason {
        case "daemon.updating", "acpmux.outdated": "cmux on this Mac is finishing an update; try again in a moment"
        case "device.revoked": "this phone was removed from this Mac: pair it again"
        case "device.replaced": "this phone's credential on this Mac was replaced by a newer one: connect again"
        case "device.full_access_changed": "this phone's access on this Mac changed: connect again"
        case "daemon.outdated": "this Mac's cmux daemon is from an older cmux and takes this phone's chats once it updates"
        case "device.pending": "this Mac is still setting up this phone's access; try again in a moment"
        case "chief.separate_agent_service":
            "Chief on this Mac runs on a separate agent service and takes this phone's agent chats only while its Full access is on"
        case "chief.owner_outdated": "an older cmux runs Chief on this Mac and takes this phone's agent chats only while its Full access is on"
        case "chief.access_unconfirmed": "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac, then try again"
        default: "the Mac refused this phone's chat"
        }
    }

    /// The mobile host's own reasons, refused with its `not_trusted`; acpmux's come through the
    /// daemon's `agent_session.not_trusted`.
    nonisolated static let hostReasons: Set<String> = ["daemon.updating", "daemon.outdated", "chief.separate_agent_service",
                                                       "chief.owner_outdated", "chief.access_unconfirmed"]

    /// The Mac's answer to `agent-session-start` refused with `reason`: the mobile host's
    /// `not_trusted` for its own reasons (``hostReasons``), the daemon's
    /// `agent_session.not_trusted` for acpmux's.
    nonisolated public static func startReply(_ reason: String) -> Data {
        let code = hostReasons.contains(reason) ? "not_trusted" : "agent_session.not_trusted"
        let retryable = ["daemon.updating", "acpmux.outdated", "device.pending"].contains(reason)
        let object: [String: Any] = ["id": "1", "ok": false, "error": english(reason), "error_code": code,
                                     "data": ["reason": reason, "retryable": retryable]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// A tab's chat start on a Mac that answers `reply` every time: asked again quietly while the
    /// answer says it passes, then read, as ``LiveWorkspaceCreationBackend/startAppTab`` does.
    public static func start(answering reply: Data, mac: String) async throws -> AppTabStartResult {
        let answer = try await LiveWorkspaceCreationBackend.askedWhilePending(
            pauses: LiveWorkspaceCreationBackend.pendingPauses, sleep: { try await Task.sleep(for: $0) }
        ) { reply }
        return try LiveWorkspaceCreationBackend.appTabStartResult(answer, cwd: "/Users/demo/app", bound: nil, mac: mac)
    }
}
#endif
