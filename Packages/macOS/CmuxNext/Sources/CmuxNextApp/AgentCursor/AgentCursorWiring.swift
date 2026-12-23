import CmuxAgentCursor
import CmuxNextAgentCursor; import CmuxNextDesign
import QuartzCore

/// App wiring of agent cursors that is not part of `AppServices` itself.
enum AgentCursorWiring {
    /// The visibility source with its change consumer: a tracked target that
    /// moves between input events (column scroll, minimize, tab or workspace
    /// switch) re-places the cursors of every content that follows it.
    static func makeVisibility(services: AppServices) -> AgentCursorVisibilitySource {
        let source = AgentCursorVisibilitySource(services: services)
        source.onChange = { [weak services] target, _ in
            guard let services else { return }
            placementsDidChange(target: target, in: services)
        }
        return source
    }

    /// Every window re-places the cursors whose last input went to `target`
    /// (a window that does not show it resolves it elsewhere and hides them).
    static func placementsDidChange(target: String, in services: AppServices) {
        for controller in services.windows.controllers {
            controller.agentCursor.placementsDidChange(target: target)
        }
    }

    /// The one app entry point for published agent input (the provider-link
    /// `input {event}` bridge and debug tools): every window gets it; only a
    /// window that draws the target makes its cursor layer.
    static func publish(_ event: AutomationInputEvent, in services: AppServices) {
        for controller in services.windows.controllers {
            controller.agentCursor.publish(event)
        }
    }

    /// One window's cursor slot on its window-level cursor layer
    /// (plans/cmux-next/agent-cursor.md), with a9's per-window resolver.
    static func slot(for controller: WindowController) -> AgentCursorWindowSlot {
        let services = controller.services
        let slot = AgentCursorWindowSlot(
            resolver: services.agentCursorVisibility.resolver(forWindow: controller.state.id),
            // Who drives and where, for a session whose caller is known (user, 2026-10-20); else the agent's name.
            label: { [weak services] session in
                if session == "cmux" { return nil }
                return services?.agentCursorTagLinks.label(for: session) ?? AgentCursorSessionLabel(sessionID: session).text
            }, motion: motionPolicy
        ) { [weak controller] in (controller?.window as? ShellWindow)?.overlayLayer.agentCursorLayer ?? CALayer() }
        slot.onUntrack = { [weak services] target in services?.agentCursorVisibility.untrack(target) }
        // The tags are links: the overlay routes the mouse to them while any shows.
        slot.onTagsChange = { [weak controller] in
            guard let controller, let overlay = (controller.window as? ShellWindow)?.overlayLayer else { return }
            overlay.setAgentCursorTags(controller.agentCursorTags)
            overlay.agentCursorTagsDidChange()
        }
        return slot
    }

    /// Every window's cursor slot, for lease fan-out.
    static var motionPolicy: AgentCursorMotionPolicy { AgentCursorMotionPolicy(animatesMovement: { Motion.cursor.animatesMovement }, animatesMovementInLayer: { Motion.cursor.animatesMovement(in: Motion.window(showing: $0)) }, cursorSpeed: { Motion.cursor.agentCursorSpeed(in: Motion.window(showing: $0)) }, glideSpeed: { Motion.cursor.agentCursorGlideSpeed($0, realTime: $1, in: Motion.window(showing: $2)) }, idleFade: { Motion.cursor.scheduledFade(.cursorHide, "opacity", from: 1, to: 0, after: $0, on: $1) }) }
    static func slots(in services: AppServices) -> [AgentCursorWindowSlot] { services.windows.controllers.map(\.agentCursor) }
}
