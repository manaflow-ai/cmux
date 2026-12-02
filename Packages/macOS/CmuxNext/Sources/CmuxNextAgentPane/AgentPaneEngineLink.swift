public import CmuxNextEngine
import Foundation

/// The agent pane's side of the engine page's own link (`engine/apps/web/src/cmux/hostLink.ts`):
/// which chat the page shows, and what the app asks it to show.
///
/// - The page reports each route (``EnginePageLocation``). A thread of this computer's engine
///   becomes the pane's chat (``AgentPaneModel/adoptSession(_:)``), so the tab records it: a reopened
///   tab, a deep link, a notification and the native chat actions all find the chat by it.
/// - When the page boots, a pane that already has a chat (a restored tab, `cmux://session/<id>`)
///   or a page to show (``AgentPaneSeed/engineRoute``, ``show(route:)``) tells the page to open it.
@MainActor
public final class AgentPaneEngineLink {
    private weak var bridge: EngineBridge?
    private weak var model: AgentPaneModel?
    /// Where the page is now; nil before the page booted.
    public private(set) var location: EnginePageLocation?
    private var pendingRoute: String?
    private var pendingThread: String?

    public init() {}

    func attach(_ bridge: EngineBridge, model: AgentPaneModel) {
        self.bridge = bridge
        self.model = model
        bridge.onLocation = { [weak self] location in self?.pageMoved(location) }
    }

    func detach() {
        bridge?.onLocation = nil
        bridge = nil
        location = nil
    }

    /// Shows one of the engine client's pages (`/usage`, `/settings/providers`), now or once the page booted.
    public func show(route: String) {
        guard let bridge, location != nil else { pendingRoute = route; return }
        bridge.navigate(route)
    }

    /// Shows thread `id` of this computer's engine, now or once the page booted.
    public func show(thread id: String) {
        guard let bridge, location != nil else { pendingThread = id; return }
        bridge.openThread(id)
    }

    private func pageMoved(_ moved: EnginePageLocation) {
        let booted = moved.boot || location == nil
        location = moved
        // A page that just booted shows what the pane holds: an asked-for page, else its chat (a chat
        // the person opened since wins over the page the tab was made for), else that page.
        if booted {
            if let route = pendingRoute {
                pendingRoute = nil
                bridge?.navigate(route)
                return
            }
            if let thread = pendingThread ?? model?.sessionId {
                pendingThread = nil
                if moved.threadId != thread {
                    bridge?.openThread(thread)
                    return
                }
            } else if let route = model?.seed?.engineRoute {
                bridge?.navigate(route)
                return
            }
        }
        if let thread = moved.threadId { model?.adoptSession(thread) }
    }
}
