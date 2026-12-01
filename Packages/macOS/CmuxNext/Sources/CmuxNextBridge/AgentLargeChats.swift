public import Foundation

/// Which agent chats are large enough to run in a renderer apart from the one small chats share
/// (`CEFOwnChatRenderer`): a chat of millions of events kept every small chat in its renderer waiting behind its
/// layout and stream work, so typing in a small chat lagged by seconds while it updated (Leo, on a long chat: "multi
/// second delays on inputs"). Small chats keep sharing one renderer, so their memory stays grouped.
///
/// A chat is large from ``eventCount`` events (acpmux `eventCount`, from the watch feed). The
/// large chats seen are kept in defaults, so a chat restored at launch, before the watch feed has its row, opens in
/// its renderer at once. A chat moves on its next load (a document cannot change renderer).
@MainActor
public final class AgentLargeChats {
    /// The event count from which a chat is large: a chat that long kept every small chat in its renderer waiting
    /// behind its layout and stream work, and few chats pass it, so the renderers it adds stay few.
    public nonisolated static let eventCount = 250_000
    static let rememberedKey = "cmux.next.largeChatSessions"
    /// The most large chats kept: far above the long chats of a real Mac, and a bound on the list.
    static let rememberedCap = 64

    private let defaults: UserDefaults
    private let store: AgentTurnStateStore
    private var remembered: [String]

    init(defaults: UserDefaults, store: AgentTurnStateStore) {
        (self.defaults, self.store) = (defaults, store)
        remembered = defaults.stringArray(forKey: Self.rememberedKey) ?? []
    }

    /// The build's large chats when on (`defaultOn`, NIGHTLY and DEV; `CMUX_NEXT_LARGE_CHAT_RENDERERS=1` or `=0`
    /// overrides either way), else nil: every chat shares.
    public static func make(
        defaultOn: Bool, env: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard, store: AgentTurnStateStore = .shared
    ) -> AgentLargeChats? {
        isEnabled(defaultOn: defaultOn, env: env) ? AgentLargeChats(defaults: defaults, store: store) : nil
    }

    nonisolated static func isEnabled(defaultOn: Bool, env: [String: String]) -> Bool {
        switch env["CMUX_NEXT_LARGE_CHAT_RENDERERS"] {
        case "1", "true", "on": true
        case "0", "false", "off": false
        default: defaultOn
        }
    }

    /// Whether chat `session` is large now: its watch row, else whether it was large before.
    public func isLarge(_ session: String) -> Bool {
        switch store.isLarge(session: session) {
        case true?: remember(session); return true
        case false?: return false
        case nil: return remembered.contains(session)
        }
    }

    private func remember(_ session: String) {
        guard !remembered.contains(session) else { return }
        remembered.append(session)
        if remembered.count > Self.rememberedCap { remembered.removeFirst(remembered.count - Self.rememberedCap) }
        defaults.set(remembered, forKey: Self.rememberedKey)
    }
}
