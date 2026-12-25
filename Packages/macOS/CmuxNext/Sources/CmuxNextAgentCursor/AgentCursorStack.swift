public import CmuxAgentCursor
public import QuartzCore

/// The agent cursor parts for one content area, wired once: the publisher
/// (the one entry point drivers call), the overlay model and the CALayer
/// host on one window-level cursor layer. With no input events it draws
/// nothing and does no work.
public final class AgentCursorStack {
    public let publisher: AgentCursorPublisher
    public let model: AgentCursorOverlayModel
    public let host: AgentCursorLayerHost
    public init(
        hostLayer: CALayer, resolver: AgentCursorTargetResolving,
        label: @escaping AgentCursorLayerHost.Labeling = { AgentCursorSessionLabel(sessionID: $0).text },
        motion: AgentCursorMotionPolicy = AgentCursorMotionPolicy()
    ) {
        let host = AgentCursorLayerHost(hostLayer: hostLayer, label: label, motion: motion)
        // The cursors glide in the host layer's window, which is the overlay child panel while a
        // Chromium page shows. A live resize or a full screen transition of that window or of the
        // window it is a child of lands them at once (`Motion.isLiveResizing` follows the parent).
        let model = AgentCursorOverlayModel(resolver: resolver, host: host, animatesMovement: { [weak hostLayer] in
            motion.animatesMovementInLayer(hostLayer)
        })
        self.host = host
        self.model = model
        publisher = AgentCursorPublisher(renderer: model)
    }

    /// The session's cursor fill: its cmux-cua palette mid color
    /// (`AgentCursorPalette.forSession`), the color the cmux-cua renderer,
    /// the lease badge and the activity rows use for that session.
    nonisolated public static func sessionColor(_ session: String) -> CGColor {
        let mid = AgentCursorPalette.forSession(session).cursorMid
        guard mid.count == 4, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return CGColor(gray: 0.96, alpha: 1)
        }
        let components = mid.map { CGFloat($0) / 255 }
        return CGColor(colorSpace: space, components: components) ?? CGColor(gray: 0.96, alpha: 1)
    }
}
