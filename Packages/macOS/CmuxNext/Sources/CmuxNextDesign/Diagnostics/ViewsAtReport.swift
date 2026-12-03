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
            var row: [String: Any] = [
                "depth": depth, "class": String(describing: type(of: view)), "frame": rect(inWindow),
                "hidden": view.isHidden, "alpha": Double(view.alphaValue),
            ]
            if let layer = view.layer {
                row["z"] = Double(layer.zPosition)
                row["masks"] = layer.masksToBounds
                row["mask"] = layer.mask != nil
                row["opaque_bg"] = (layer.backgroundColor?.alpha ?? 0) >= 1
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
}
#endif
