public import CmuxAgentCursor
public import CoreGraphics

/// What the overlay layer host draws. The host owns the CALayers (one cursor
/// per session, in the window's OverlayPlane above Chromium pages); this
/// model owns no layers and no timers.
public enum AgentCursorCommand: Equatable, Sendable {
    /// First input of a session: show its cursor at `point`, no travel.
    case place(session: String, point: CGPoint)
    /// Travel along `plan` (one keyframe animation on the render server).
    case glide(session: String, plan: GlidePlan)
    /// The visible page the session's cursor is in, in overlay coordinates:
    /// its name tag and caption stay inside it (``AgentCursorTagLayout``).
    /// Sent before each place or glide into a visible target.
    case confine(session: String, bounds: CGRect)
    /// An input landed where the cursor already is (a second click on one button, a key in the
    /// field it just clicked): no travel, but the cursor shows again, as after a place or glide
    /// (it may have faded since its agent's last action), and its idle wait restarts.
    case touch(session: String)
    /// Click feedback at the cursor's current point.
    case pulse(session: String)
    /// Show `text` in the keystroke caption beside the cursor (what the
    /// agent types, ``AgentKeystrokeCaption``); it fades when typing stops.
    case caption(session: String, text: String)
    /// The target is hidden: point at its tab chip or column edge.
    case indicate(session: String, anchor: CGPoint)
    /// The target is not in this window.
    case hide(session: String)
    /// The target moved, showed or hid with no agent action (the person switched tabs or
    /// workspaces, scrolled, resized): the cursor goes to `point`, as a dot there when
    /// `indicates` (a hidden target's tab chip), and keeps the idle hide the agent's last
    /// action armed, so a cursor whose agent went idle does not come back.
    case reposition(session: String, point: CGPoint, indicates: Bool)
    /// The person paused or took over: draw the cursor as an outline, still.
    case setPaused(session: String, paused: Bool)
    /// The lease ended.
    case remove(session: String)
}

@MainActor
public protocol AgentCursorLayerHosting: AnyObject {
    func apply(_ command: AgentCursorCommand)
}
