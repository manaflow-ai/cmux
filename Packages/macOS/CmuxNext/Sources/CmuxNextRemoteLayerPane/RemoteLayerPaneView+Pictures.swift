package import AppKit
package import CmuxNextScreenshots
import CmuxNextDesign
import CmuxTheme

extension RemoteLayerPaneView {
    /// What `helper shot` draws under the helper's picture: the pane's background, opaque. Under a running helper the
    /// pane's own layers are clear and the content area behind them paints the ground (or, in a see-through window, the
    /// window's glass or picture shows), which the helper's clear canvas lets show through.
    var pictureGround: CGColor { themeScope.tokens.contentBackground.withAlpha(1).cgColor }

    /// The any-content panes shown in `window` as layers of a screenshot of the window: the window server's image of
    /// the window leaves hosted contexts out, so each running helper's own picture is painted over its pane, under the
    /// window's in-window overlays (a dialog's card) and inside the part of the pane that shows. A helper that gives no
    /// picture, or does not respond, gets the not-captured stripes. Panes without a helper are the window's own drawing.
    /// - Returns: The layers, how many panes they stand for, and how many gave no picture.
    package static func pictureLayers(in window: NSWindow) async -> (layers: [WindowImageLayer], pages: Int, failed: Int) {
        var panes: [RemoteLayerPaneView] = []
        func collect(_ view: NSView) {
            if let pane = view as? RemoteLayerPaneView {
                let phase = pane.session?.phase
                if !pane.isHiddenOrHasHiddenAncestor, phase == .running || phase == .notResponding { panes.append(pane) }
                return
            }
            view.subviews.forEach(collect)
        }
        if let content = window.contentView { collect(content) }
        let shown = panes.map { (rect: $0.convert($0.bounds, to: nil), shown: $0.convert($0.visibleRect, to: nil)) }
        // Every pane at once, so helpers that do not answer cost one timeout, not one each. A hung helper cannot draw a
        // picture; the screen shows its last frame, dimmed.
        let sessions = panes.map { $0.session?.phase == .running ? $0.session : nil }
        let asks = sessions.enumerated().map { index, session in
            // task-owner: awaited just below, in pane order; inherits this main-actor method's isolation
            Task { shown[index].shown.isEmpty ? nil : await session?.picture() }
        }
        var images: [CGImage?] = []
        for ask in asks { images.append(await ask.value) }
        let holes = WindowOverlayHost.inWindowOverlayRects(of: window)
        var result: (layers: [WindowImageLayer], pages: Int, failed: Int) = ([], 0, 0)
        for (index, frame) in shown.enumerated() where !frame.shown.isEmpty {
            result.pages += 1
            guard let image = images[index] else {
                result.failed += 1
                result.layers += Self.rects(frame.shown, minus: holes).map { .notCaptured($0) }  // a dialog's card stays
                continue
            }
            result.layers.append(.page(image, frame.rect, holes: holes, clip: WindowImageClip(CGPath(rect: frame.shown, transform: nil))))
        }
        return result
    }
    /// `rect` without `holes`, as rects that do not overlap.
    static func rects(_ rect: NSRect, minus holes: [NSRect]) -> [NSRect] {
        holes.reduce([rect]) { pieces, hole in
            pieces.flatMap { piece -> [NSRect] in
                let cut = piece.intersection(hole)
                guard !cut.isEmpty else { return [piece] }
                return [
                    NSRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                    NSRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                    NSRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                    NSRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
    }
}
