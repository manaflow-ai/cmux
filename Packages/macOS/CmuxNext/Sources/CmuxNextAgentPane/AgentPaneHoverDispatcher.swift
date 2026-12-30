import Foundation

/// Chooses the local agent pane page that reads a hovered sidebar chat ahead (`chat.prefetch`) and
/// cancels the previous reader when the active reader changes or hover leaves.
///
/// Priority prefers an awake (`!pageIsFrozen`) connected (`clientReady`) local (`!remoteChat`) page,
/// then a frozen connected local page (thawed via `beforePageWork` before forwarding so its hover
/// dwell timer can run), then awake/frozen local pages still finishing their connection. Within each
/// tier:
/// 1. The focused local chat on screen (`shown`),
/// 2. The first matching parked New Tab spare (`spares`) — which clicking a cold chat adopts directly,
/// 3. The first matching untouched idle New Tab page (`idle`, queried lazily with the tier predicate),
/// 4. A parked/hidden local workspace chat (`fallback`, e.g. while showing Home / Settings / Apps).
/// A remote chat page (`remoteChat == true`) is never picked because its acpmux is not this Mac's.
@MainActor
public final class AgentPaneHoverDispatcher {
    private weak var lastReader: AgentPaneView?

    public init() {}

    private static func isLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat
    }

    private static func isAwakeLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat && !view.pageIsFrozen
    }

    private static func isConnectedLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat && view.model.clientReady
    }

    private static func isAwakeConnectedLocal(_ view: AgentPaneView) -> Bool {
        !view.model.remoteChat && view.model.clientReady && !view.pageIsFrozen
    }

    private static func pick(
        where match: @escaping (AgentPaneView) -> Bool,
        shown: AgentPaneView?,
        spares: [AgentPaneView],
        idle: ((AgentPaneView) -> Bool) -> AgentPaneView?,
        fallback: AgentPaneView?
    ) -> AgentPaneView? {
        if let shown, match(shown) { return shown }
        if let spare = spares.first(where: match) { return spare }
        if let idleView = idle(match), match(idleView) { return idleView }
        if let fallback, match(fallback) { return fallback }
        return nil
    }

    public static func reader(
        shown: AgentPaneView?,
        spares: [AgentPaneView],
        idle: ((AgentPaneView) -> Bool) -> AgentPaneView? = { _ in nil },
        fallback: AgentPaneView? = nil
    ) -> AgentPaneView? {
        pick(where: isAwakeConnectedLocal, shown: shown, spares: spares, idle: idle, fallback: fallback)
            ?? pick(where: isConnectedLocal, shown: shown, spares: spares, idle: idle, fallback: fallback)
            ?? pick(where: isAwakeLocal, shown: shown, spares: spares, idle: idle, fallback: fallback)
            ?? pick(where: isLocal, shown: shown, spares: spares, idle: idle, fallback: fallback)
    }

    /// Forwards the hovered local chat `session` (nil: pointer left or hovered a tab that already has
    /// a view / is remote). Cancels the prior reader when the reader changes or hover clears, thaws a
    /// frozen reader before forwarding so its hover dwell timer can run, and sends no script when idle
    /// and clearing.
    @discardableResult
    public func forward(
        _ session: String?,
        shown: AgentPaneView?,
        spares: [AgentPaneView],
        idle: ((AgentPaneView) -> Bool) -> AgentPaneView? = { _ in nil },
        fallback: AgentPaneView? = nil
    ) -> AgentPaneView? {
        let target = session == nil ? nil : Self.reader(shown: shown, spares: spares, idle: idle, fallback: fallback)
        if let previous = lastReader, previous !== target {
            previous.forwardHover(nil)
        }
        if let session, let target {
            target.model.transport.beforePageWork?()
            target.forwardHover(session)
            lastReader = target
            return target
        }
        lastReader = nil
        return nil
    }
}
