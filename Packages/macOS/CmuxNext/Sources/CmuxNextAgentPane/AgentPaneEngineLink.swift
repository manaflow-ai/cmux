public import CmuxNextEngine
import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.engine-link")

/// What an engine page opens on: a chat of this computer's engine, or one of the client's own
/// pages (a path on its origin, such as `/usage` or `/settings/providers?instanceId=…`).
public nonisolated enum EnginePageTarget: Sendable, Equatable {
    case thread(String)
    case route(String)
}

/// The agent pane's side of the engine page's own link (`engine/apps/web/src/cmux/hostLink.ts`):
/// which chat the page shows, and what the app asks it to show.
///
/// - The page's first location is part of its initial state: the URL the pane loads names the
///   pane's chat, else the page the tab was made for (``loadTarget()``,
///   ``AgentPaneSource/enginePageURL(for:)``). The page decides once from it, before any landing
///   runs, so nothing is sent at boot and nothing corrects the page later.
/// - The page reports each route (``EnginePageLocation``). A thread of this computer's engine
///   becomes the pane's chat (``AgentPaneModel/adoptSession(_:)``), so the tab records it: a reopened
///   tab, a deep link, a notification and the native chat actions all find the chat by it.
/// - A target for a page that is already open is a command the page acks (``show(_:)``), sent once.
@MainActor
public final class AgentPaneEngineLink {
    private weak var bridge: EngineBridge?
    private weak var model: AgentPaneModel?
    /// Where the page is now; nil before the page booted.
    public private(set) var location: EnginePageLocation?
    /// The target the last load's URL carried.
    private var loaded: EnginePageTarget?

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

    /// What the pane holds now: its chat (a chat the person opened since wins over the page the tab
    /// was made for), else that page, else nothing (the page lands in the workspace folder).
    var target: EnginePageTarget? {
        if let thread = model?.sessionId { return .thread(thread) }
        return model?.seed?.engineRoute.map(EnginePageTarget.route)
    }

    /// The target a page load opens on (each load, a reload after a crash too), recorded for the boot.
    func loadTarget() -> EnginePageTarget? {
        loaded = target
        location = nil
        return loaded
    }

    /// Shows `target` in the open page: one command, which the page answers once the route
    /// resolved. False when the page refused it or is gone; the command is not sent again.
    @discardableResult
    public func show(_ target: EnginePageTarget) async -> Bool {
        guard let bridge else { return false }
        let acked: Bool
        switch target {
        case .thread(let id): acked = await bridge.openThread(id)
        case .route(let path): acked = await bridge.navigate(path)
        }
        if !acked { logger.error("engine page did not show the pane's \(Self.kind(target), privacy: .public)") }
        return acked
    }

    private func pageMoved(_ moved: EnginePageLocation) {
        let booted = moved.boot || location == nil
        location = moved
        // The URL carried what the pane held at the load. A chat or page the pane got between the
        // load and the boot is a command to the open page.
        if booted, let now = target, now != loaded, !Self.shows(moved, now) {
            loaded = now
            // task-owner: one command to this page; its ack (or none) is logged in show(_:)
            Task { await self.show(now) }
            return
        }
        if let thread = moved.threadId { model?.adoptSession(thread) }
    }

    /// True when the page at `location` shows `target` already.
    private static func shows(_ location: EnginePageLocation, _ target: EnginePageTarget) -> Bool {
        switch target {
        case .thread(let id): location.threadId == id
        case .route(let path): location.path == (path.split(separator: "?").first.map(String.init) ?? path)
        }
    }

    private static func kind(_ target: EnginePageTarget) -> String {
        switch target {
        case .thread: "chat"
        case .route(let path): "page \(path.split(separator: "?").first.map(String.init) ?? path)"
        }
    }
}
