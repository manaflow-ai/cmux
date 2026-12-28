import CmuxNextCompat
import Foundation

extension AgentPaneView {
    /// Tells this pane's page that session `session`'s avatar was set or removed (in any pane), so its
    /// cards and sender chips ask for it again (agentAvatar.ts `agentAvatarChanged`).
    public func agentAvatarChanged(_ session: String) {
        evaluateScript(agentAvatarChangedScript(session))
    }
}

private nonisolated let agentAvatarChangedPrefix = Array("window.cmuxAcpmuxBridge?.agentAvatarChanged?.(".utf8)
private nonisolated let agentAvatarChangedSuffix = Array(");".utf8)

private nonisolated func agentAvatarChangedScript(_ session: String) -> String {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(agentAvatarChangedPrefix.count + session.utf8.count + agentAvatarChangedSuffix.count + 2)
    bytes.append(contentsOf: agentAvatarChangedPrefix)
    JSONCoders.appendJSONString(session, to: &bytes, escapeLineSeparators: true)
    bytes.append(contentsOf: agentAvatarChangedSuffix)
    return String(decoding: bytes, as: UTF8.self)
}
