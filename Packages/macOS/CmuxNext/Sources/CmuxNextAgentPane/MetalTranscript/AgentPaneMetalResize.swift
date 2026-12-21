import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript

/// The Metal half's frame as its pane lays out (``AgentPaneMetalSide/split(_:_:)``). A pane laid out at no size, as a
/// chat switch can lay it out for a pass, keeps the half's last frame: resizing to it laid the chat out at that size and
/// presented a frame of nothing (verify on 7ca739a: blank frames 268 and 218 ms into chat switches). A new real size
/// draws in the same pass, as a live resize does (`MetalTranscriptNSView.setFrameSize`), so the layer never shows the
/// old frame stretched or an empty drawable before the link's next tick.
enum AgentPaneMetalResize {
    /// The smallest half the chat is laid out in: under it nothing of a row fits.
    static let minimum: CGFloat = 8

    /// The right half of a pane laid out at `frame`, or nil to keep `current`: the same frame, or one with no room.
    static func half(of frame: NSRect, current: NSRect) -> NSRect? {
        let left = (frame.width / 2).rounded(.down)
        let half = NSRect(x: frame.minX + left, y: frame.minY, width: frame.width - left, height: frame.height)
        guard half.width >= minimum, half.height >= minimum, half != current else { return nil }
        return half
    }

    /// Puts `view` (and `cover` over it) at `frame`, runs `placed` (the host keeps its reader's place at the new size)
    /// and, when it is on screen, draws it in this pass.
    @MainActor
    static func move(_ view: MetalTranscriptNSView, cover: NSView, to frame: NSRect, placed: () -> Void = {}) {
        view.frame = frame
        cover.frame = frame
        placed()
        guard view.window?.isVisible == true, let layer = view.layer as? CAMetalLayer else { return }
        view.surface.drawIfNeeded(layer: layer, showsIndicator: false)
    }
}
#endif
