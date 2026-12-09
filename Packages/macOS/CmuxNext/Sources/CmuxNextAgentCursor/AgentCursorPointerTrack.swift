public import CmuxAgentCursor
public import CoreGraphics

/// One session's agent cursor fed only points (a Chief's Linux screen, whose capture has no
/// pointer): the first point places it, each later point glides there with Computer Use's motion,
/// and nil removes it.
public final class AgentCursorPointerTrack {
    private let host: any AgentCursorLayerHosting
    private let session: String
    private let motion: GlideMotion
    private var last: CGPoint?

    public init(host: any AgentCursorLayerHosting, session: String, motion: GlideMotion = GlideMotion()) {
        self.host = host
        self.session = session
        self.motion = motion
    }

    /// Shows the cursor at `point`, kept inside `bounds`; nil removes it.
    public func show(_ point: CGPoint?, in bounds: CGRect) {
        defer { last = point }
        guard let point else { return host.apply(.remove(session: session)) }
        host.apply(.confine(session: session, bounds: bounds))
        guard let from = last, from != point else { return host.apply(.place(session: session, point: point)) }
        host.apply(.glide(session: session, plan: motion.codexPlan(fromX: from.x, fromY: from.y,
                                                                   toX: point.x, toY: point.y, endHeading: 0)))
    }
}
