import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextUpdater
import Foundation

/// Large chats run in a renderer apart from the one small chats share (`CEFOwnChatRenderer`): a chat of millions of
/// events kept every small chat in its renderer waiting behind its layout and stream work, so typing in a small chat
/// lagged by seconds while it updated (Leo, on a long chat: "multi second delays on inputs"). Small chats keep sharing
/// one renderer, so their memory stays grouped.
///
/// A chat is large from ``AgentChatDetail/largeEventCount`` events (acpmux `eventCount`, from the watch feed). The
/// large chats seen are kept (``remembered``), so a chat restored at launch, before the watch feed has its row, opens
/// in its renderer at once. A chat moves on its next load (a document cannot change renderer).
///
/// On by default in NIGHTLY and DEV builds, off in release until it has run there; `CMUX_NEXT_LARGE_CHAT_RENDERERS=1`
/// or `=0` overrides either way.
@MainActor
enum LargeChatRenderers {
    static let rememberedKey = "cmux.next.largeChatSessions"
    /// The most large chats kept: far above the long chats of a real Mac, and a bound on the list.
    static let rememberedCap = 64

    nonisolated static func isEnabled(track: UpdateTrack, env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch env["CMUX_NEXT_LARGE_CHAT_RENDERERS"] {
        case "1", "true", "on": return true
        case "0", "false", "off": return false
        default: return track == .nightlyNext || track == .nightly || track == .development
        }
    }

    private static var remembered: [String] = []

    /// Starts answering ``AgentPaneModel/isLargeChat`` when on in this build.
    static func start(defaults: UserDefaults = .standard) {
        guard isEnabled(track: UpdateBuildIdentity.main().track) else { return }
        remembered = defaults.stringArray(forKey: rememberedKey) ?? []
        AgentPaneModel.isLargeChat = { session in isLarge(session, defaults: defaults) }
    }

    static func isLarge(_ session: String, defaults: UserDefaults = .standard) -> Bool {
        switch AgentTurnStateStore.shared.isLarge(session: session) {
        case true?:
            remember(session, defaults: defaults)
            return true
        case false?:
            return false
        case nil:
            return remembered.contains(session)
        }
    }

    private static func remember(_ session: String, defaults: UserDefaults) {
        guard !remembered.contains(session) else { return }
        remembered.append(session)
        if remembered.count > rememberedCap { remembered.removeFirst(remembered.count - rememberedCap) }
        defaults.set(remembered, forKey: rememberedKey)
    }
}
