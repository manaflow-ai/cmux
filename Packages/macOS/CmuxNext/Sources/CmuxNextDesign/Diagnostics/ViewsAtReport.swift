#if DEBUG
public import AppKit

/// `debug.views_at {x, y}` (DEBUG builds): every view of a window whose frame contains the point (window points from
/// the top left), deepest last, each with its class, frame in the window, hidden and alpha, its layer's `zPosition`,
/// `masksToBounds`, mask, background and animation keys, and the layer's presentation frame. For a region that shows
/// the wrong thing (a zoomed pane that stayed dark at its old left edge): which view and layer is on top there, and
/// whether a move or a mask is still on it. Plain Foundation values (the App's route makes them the socket's JSON).
@MainActor
public struct ViewsAtReport {
    public init() {}
    public static func report(in window: NSWindow, x: Double, y: Double) -> [String: Any] {
        guard let root = window.contentView else { return ["error": "no window"] }
        let point = NSPoint(x: x, y: window.frame.height - y)
        func rect(_ r: CGRect) -> [Double] { [r.minX, window.frame.height - r.maxY, r.width, r.height].map { Double($0) } }
        var rows: [[String: Any]] = []
        func walk(_ view: NSView, depth: Int) {
            let inWindow = view.convert(view.bounds, to: nil)
            guard inWindow.contains(point), rows.count < 200 else { return }
            var row = Self.row(view, rect: rect(inWindow))
            row["depth"] = depth
            if let layer = view.layer {
                row["z"] = Double(layer.zPosition)
                row["masks"] = layer.masksToBounds
                row["mask"] = layer.mask != nil
                row["animations"] = layer.animationKeys() ?? []
                if let presented = layer.presentation(), let superlayer = layer.superlayer {
                    row["presented"] = rect(superlayer.convert(presented.frame, to: root.layer))
                }
                row["sublayers"] = layer.sublayers?.count ?? 0
            }
            rows.append(row)
            guard !view.isHidden else { return }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return ["point": [x, y], "views": rows]
    }

    /// `debug.views_at {class}`: every view of `window` whose class name is `className`, at any point and hidden or not
    /// (a parked page's view too), with its address, so two reads tell one view from another (a page view made again).
    public static func views(ofClass className: String, in window: NSWindow) -> [String: Any] {
        guard let root = window.contentView else { return ["error": "no window"] }
        func rect(_ r: CGRect) -> [Double] { [r.minX, window.frame.height - r.maxY, r.width, r.height].map { Double($0) } }
        var rows: [[String: Any]] = []
        func walk(_ view: NSView) {
            guard rows.count < 50 else { return }
            if String(describing: type(of: view)) == className {
                var row = Self.row(view, rect: rect(view.convert(view.bounds, to: nil)))
                row["hidden_or_ancestor"] = view.isHiddenOrHasHiddenAncestor
                row["alpha_with_ancestors"] = sequence(first: view, next: \.superview).map { Double($0.alphaValue) }.reduce(1, *)
                rows.append(row)
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return ["class": className, "views": rows]
    }

    /// One view's identity and ground: its address, class, frame, hidden flag and alpha, and its layer's `isOpaque`,
    /// background colour (sRGB components and alpha) and whether that colour is opaque.
    private static func row(_ view: NSView, rect: [Double]) -> [String: Any] {
        var row: [String: Any] = [
            "address": String(describing: Unmanaged.passUnretained(view).toOpaque()), "class": String(describing: type(of: view)),
            "frame": rect, "hidden": view.isHidden, "alpha": Double(view.alphaValue),
        ]
        guard let layer = view.layer else { return row }
        row["opaque_bg"] = (layer.backgroundColor?.alpha ?? 0) >= 1
        row["layer_is_opaque"] = layer.isOpaque
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return row }
        let color = layer.backgroundColor.flatMap { $0.converted(to: sRGB, intent: .defaultIntent, options: nil) }
        row["background"] = color?.components.map { $0.map { (Double($0) * 1000).rounded() / 1000 } } ?? []
        return row
    }
}
#endif
