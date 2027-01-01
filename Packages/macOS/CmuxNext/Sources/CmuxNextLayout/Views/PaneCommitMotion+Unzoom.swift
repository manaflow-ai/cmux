import AppKit
import CmuxNextDesign

/// What an unzoom's move puts on its screen: the pane that had the screen closes to its place over the panes that
/// come back, with its last frame under its moving clip and its live content hidden until the render-server swap.
extension PaneCommitMotion {
    /// Result of ``panesPlaced(on:)`` for ``PaneZoomDim``.
    enum Placement {
        case none
        case started(act: Act, change: Change)
        /// A burst before commit returned to the exact pane set, zoom state, and layer frames already shown.
        case roundTrip
    }

    func isRoundTrip(_ armed: Armed, batchHolds: Set<ObjectIdentifier>, on screen: ScreenContentView) -> Bool {
        guard armed.roundTrip, armed.zoomed == screen.zoomed, armed.panes == Set(screen.layout.panes) else { return false }
        for pane in screen.paneFrames.keys {
            guard let host = screen.context.hosts[pane], host.superview === screen, !host.isHidden,
                  let layer = host.layer, armed.frames[ObjectIdentifier(host)] == layer.frame else { return false }
        }
        if inFlight {
            for id in batchHolds {
                if let hold = holds.removeValue(forKey: id) { endHold(hold.holder, of: hold.host) }
            }
        } else {
            finish()
        }
        return true
    }

    /// The identifier of the view that shows an unzoom's last frame.
    static let lastFrameName = "pane.commit.lastFrame"

    /// A pane's last frame, taken before the pane's content heard a new size: the giver view, its picture, and where
    /// it showed in the pane's host.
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
    /// corner keeps its picture and the moving clip cuts it. While `last` shows, only `last.giver`'s live layer is
    /// hidden (`opacity = 0`) in the same disabled-actions transaction so sibling tab-strip chrome stays visible while
    /// translucent/see-through surfaces never alpha double-draw text over text. Discrete render-server opacity steps
    /// swap `last` (`1 -> 0`) and `giver` (`0 -> saved`) at `duration` so a stalled main thread never leaves the old
    /// snapshot up. Returning panes' overlay chrome is masked under the same cutout instead of fading unmasked over
    /// the shrinking pane.
    func closeOver(_ change: Change, last: Taken?, others: [PaneHostView], _ token: MotionSpring, duration: TimeInterval) {
        guard let layer = change.host.layer else { return }
        if raised?.host !== change.host {
            lower()
            raised = (host: change.host, z: layer.zPosition)
        }
        layer.zPosition = 1
        if let last, last.host === change.host {
            let giver = last.giver
            if giver.isDescendant(of: change.host) {
                giver.wantsLayer = true
                if let giverLayer = giver.layer {
                    let savedOpacity = giverLayer.opacity
                    hiddenUnzoomContent = (layer: giverLayer, opacity: savedOpacity)
                    giverLayer.opacity = 0
                    addEndOpacityStep(from: 0, to: savedOpacity, after: duration, on: giverLayer)
                }
            }
            let clip = change.host.clipView
            let view = PaneLastFrameView(last.frame, frame: clip.convert(last.rect, from: change.host))
            clip.addSubview(view, positioned: .above, relativeTo: nil)
            view.layer?.zPosition = 1
            if let lastLayer = view.layer {
                addEndOpacityStep(from: 1, to: 0, after: duration, on: lastLayer, track: false)
            }
            lastFrame = view
        }
        cutChrome(others, by: change, token, duration: duration)
    }

    /// Takes an unzoom's last frame away and restores its hidden live content layer: the motion ends, or a second act
    /// shows another layout.
    func dropLastFrame() {
        lastFrame?.layer?.removeAnimation(forKey: Self.endOpacityKey)
        lastFrame?.removeFromSuperview()
        lastFrame = nil
        if let hidden = hiddenUnzoomContent {
            hidden.layer.removeAnimation(forKey: Self.endOpacityKey)
            hidden.layer.opacity = hidden.opacity
            hiddenUnzoomContent = nil
        }
    }

    /// The pane that an unzoom put above the others gets its `zPosition` back.
    func lower() {
        if let raised { raised.host.layer?.zPosition = raised.z }
        raised = nil
    }
}

/// Shows a pane's last frame as it is: AppKit never draws over it, and it takes no click.
final class PaneLastFrameView: NSView {
    static let noActions: [String: any CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
    private let picture: Any

    // The layer shows the picture as it is.
    nonisolated override var wantsUpdateLayer: Bool { true }

    init(_ last: PaneCommitMotionLastFrame, frame: CGRect) {
        picture = last.contents
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier(PaneCommitMotion.lastFrameName)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.actions = Self.noActions
        layer?.contentsGravity = last.gravity
        layer?.contentsScale = last.scale
        layer?.contents = last.contents
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        guard (layer?.contents as AnyObject?) !== (picture as AnyObject?) else { return }
        layer?.contents = picture
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
