import AppKit
import CmuxNextDesign

/// What an unzoom's move puts on its screen: the pane that had the screen closes to its place over the panes that
/// come back, with its last frame under its moving clip.
extension PaneCommitMotion {
    /// The identifier of the view that shows an unzoom's last frame.
    static let lastFrameName = "pane.commit.lastFrame"

    /// A pane's last frame, taken before the pane's content heard a new size: the picture, the view that gave it, and
    /// where it showed in the pane's host.
    struct Taken {
        let host: PaneHostView
        let giver: NSView
        let frame: PaneCommitMotionLastFrame
        let rect: CGRect
    }

    /// The last frame of `host`'s content as it shows now; nil: the content gives none.
    static func takeLastFrame(of host: PaneHostView) -> Taken? {
        guard let giver = host.content.paneCommitMotionLastFrameGiver, let frame = giver.paneCommitMotionLastFrame else { return nil }
        return Taken(host: host, giver: giver, frame: frame, rect: host.convert(frame.rect, from: giver))
    }

    /// The pane of `change` closes from its screen's size over the panes that came back (`others`), which show at
    /// their places from this frame. Its host goes above each other pane of its screen until the motion's end.
    /// `last` shows over its content where it showed before, at its old size, not scaled, so the pane's top leading
    /// corner keeps its picture and the moving clip cuts it: it is in the clip, so the clip's inset and rounded corners
    /// cut it, not the host's square edge, a padding outside the outline; a content that keeps its own picture has none. The
    /// view that gave `last` does not show while `last` does (``PaneLastFrameView/cover(_:)``): each point of the pane
    /// shows one picture. The rings of the others come with the move, so none shows over the pane at the start.
    func closeOver(_ change: Change, last: Taken?, others: [PaneHostView], _ token: MotionSpring) {
        guard let layer = change.host.layer else { return }
        if raised?.host !== change.host {
            lower()
            raised = (host: change.host, z: layer.zPosition)
        }
        layer.zPosition = 1
        if let last, last.host === change.host {
            let clip = change.host.clipView
            let view = PaneLastFrameView(last.frame, frame: clip.convert(last.rect, from: change.host))
            clip.addSubview(view, positioned: .above, relativeTo: nil)
            view.layer?.zPosition = 1
            // The content under the picture has its new size already. In a see-through window the picture's ground is
            // clear, so that content's new text showed through its old text for the whole move.
            if let content = last.giver.layer { view.cover(content) }
            lastFrame = view
        }
        for host in others {
            guard let ring = host.chrome.layer, ring.opacity > 0 else { continue }
            add("opacity", from: NSNumber(value: -ring.opacity), to: NSNumber(value: Float(0)), on: ring, token)
        }
    }

    /// Takes an unzoom's last frame away: the motion ends, or a second act shows another layout. The content under it
    /// shows again in the same transaction (the callers open one), so no frame shows both or neither.
    func dropLastFrame() {
        (lastFrame as? PaneLastFrameView)?.uncover()
        lastFrame?.removeFromSuperview()
        lastFrame = nil
    }

    /// The pane that an unzoom put above the others gets its `zPosition` back.
    func lower() {
        if let raised { raised.host.layer?.zPosition = raised.z }
        raised = nil
    }
}

/// Shows a pane's last frame as it is: AppKit never draws over it, and it takes no click.
final class PaneLastFrameView: NSView {
    private let picture: Any

    // The layer shows the picture as it is.
    nonisolated override var wantsUpdateLayer: Bool { true }

    init(_ last: PaneCommitMotionLastFrame, frame: CGRect) {
        picture = last.contents
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier(PaneCommitMotion.lastFrameName)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.contentsGravity = last.gravity
        layer?.contentsScale = last.scale
        layer?.contents = last.contents
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        layer?.contents = picture
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The key of the step that hides the content under the picture (``cover(_:)``).
    static let coverKey = "pane.commit.lastFrame.cover"
    /// The layer of the content that this picture hides while it shows.
    private weak var covered: CALayer?

    /// Hides `layer`, the content that gave this picture, while the picture shows over it. Nothing can rely on the
    /// picture's ground to cover that content: in a see-through window it is clear. The step adds -1 to the layer's
    /// opacity on the render server and holds it until ``uncover()``: no model value changes, the content keeps
    /// drawing, and no clock ends the step before the picture goes.
    func cover(_ layer: CALayer) {
        // motion: allow a constant hide with no time of its own, held until uncover(); it only runs inside a gated move
        let hide = CABasicAnimation(keyPath: "opacity")
        hide.fromValue = NSNumber(value: Float(-1))
        hide.toValue = NSNumber(value: Float(-1))
        hide.isAdditive = true
        hide.fillMode = .forwards
        hide.isRemovedOnCompletion = false
        layer.add(hide, forKey: Self.coverKey)
        covered = layer
    }

    /// The content under the picture shows again: the picture goes.
    func uncover() {
        covered?.removeAnimation(forKey: Self.coverKey)
        covered = nil
    }
}
