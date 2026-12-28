import Foundation

/// Chooses the local agent pane page that reads a hovered sidebar chat ahead (`chat.prefetch`) and
/// cancels the previous reader when the active reader changes or hover leaves.
///
/// Priority prefers a connected (`clientReady`) local (`!remoteChat`) page:
/// 1. The focused local chat on screen (`shown`),
/// 2. The first connected parked New Tab spare (`spares`) — which clicking a cold chat adopts directly,
/// 3. An untouched idle New Tab page (`idle`, evaluated lazily at most once),
/// 4. A hidden local workspace chat (`fallback`, e.g. while showing Home / Settings / Apps) when no
///    spare or idle page is connected,
/// followed by the same order for local pages still finishing their connection. A remote chat page
/// (`remoteChat == true`) is never picked because its acpmux is not this Mac's.
@MainActor
public final class AgentPaneHoverDispatcher {
    private weak var lastReader: AgentPaneView?

    public init() {}

    private static func isLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat
    }

    private static func isConnectedLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat && view.model.clientReady
    }

    public static func reader(
        shown: AgentPaneView?,
        spares: [AgentPaneView],
        idle: () -> AgentPaneView? = { nil },
        fallback: AgentPaneView? = nil
    ) -> AgentPaneView? {
        if let shown, isConnectedLocal(shown) { return shown }
        if let spare = spares.first(where: isConnectedLocal) { return spare }
        let idleView = idle()
        if let idleView, isConnectedLocal(idleView) { return idleView }
        if let fallback, isConnectedLocal(fallback) { return fallback }
        if let shown, isLocal(shown) { return shown }
        if let spare = spares.first(where: isLocal) { return spare }
        if let idleView, isLocal(idleView) { return idleView }
        if let fallback, isLocal(fallback) { return fallback }
        return nil
    }

    /// Forwards the hovered local chat `session` (nil: pointer left or hovered a tab that already has
    /// a view / is remote). Cancels the prior reader when the reader changes or hover clears, and
    /// sends no script when idle and clearing.
    @discardableResult
    public func forward(
        _ session: String?,
        shown: AgentPaneView?,
        spares: [AgentPaneView],
        idle: () -> AgentPaneView? = { nil },
        fallback: AgentPaneView? = nil
    ) -> AgentPaneView? {
        let target = session == nil ? nil : Self.reader(shown: shown, spares: spares, idle: idle, fallback: fallback)
        if let previous = lastReader, previous !== target {
            previous.forwardHover(nil)
        }
        if let session, let target {
            target.forwardHover(session)
            lastReader = target
            return target
        }
        lastReader = nil
        return nil
    }
}
