public import AppKit
import CmuxNextCompat
import QuartzCore

/// `debug.layers` `page_views[].geometry`: the in-tree page's views and layers as AppKit and Core Animation hold them,
/// so a check compares where the page draws with where its view is (in-tree-regressions.md bug 13).
///
/// Every view under the container (the page's `WebContentsViewCocoa` and `RenderWidgetHostViewCocoa`) with its frame,
/// bounds and flip, and every layer under each view's layer with its frame, bounds, geometry flip and autoresizing mask;
/// a `CALayerHost` (Chromium's GPU output) adds its context id, a layer with running animations their keys
/// (`animation_keys`) and one not fully opaque its `opacity`. Rects are [x, y, w, h] in the parent's coordinates.
/// `fits` is false when a layer that holds the page's pixels (a layer with a `CALayerHost` under it, or one) is not the
/// size of the view that owns it: the page then draws offset in, or short of, its pane.
enum InTreePageGeometry {
    static func report(_ container: NSView) -> [String: Any] {
        var misfits: [[String: Any]] = []
        let tree = view(container, depth: 0, misfits: &misfits)
        return ["tree": tree, "fits": misfits.isEmpty, "misfits": misfits]
    }

    private static func view(_ view: NSView, depth: Int, misfits: inout [[String: Any]]) -> [String: Any] {
        var out: [String: Any] = [
            "class": NSStringFromClass(type(of: view)), "frame": rect(view.frame), "bounds": rect(view.bounds),
            "flipped": view.isFlipped, "hidden": view.isHidden,
        ]
        if let layer = view.layer {
            out["layer"] = self.layer(layer, owner: view, depth: 0, misfits: &misfits)
        }
        if depth < 4 {
            out["subviews"] = view.subviews.map { self.view($0, depth: depth + 1, misfits: &misfits) }
        }
        return out
    }

    private static func layer(_ layer: CALayer, owner: NSView, depth: Int, misfits: inout [[String: Any]]) -> [String: Any] {
        var out: [String: Any] = [
            "class": NSStringFromClass(type(of: layer)), "frame": rect(layer.frame), "bounds": rect(layer.bounds),
            "geometry_flipped": layer.isGeometryFlipped, "autoresizing": Int(layer.autoresizingMask.rawValue),
            "hidden": layer.isHidden,
        ]
        if !CATransform3DIsIdentity(layer.transform) { out["transform"] = true }
        // A page that fades or moves in (a Core Animation action on one of its layers, as a tab show ran before
        // `CEFInTreePageView.quietActionKeys`) shows here while it runs: read right after a show.
        if let keys = layer.animationKeys(), !keys.isEmpty { out["animation_keys"] = keys.sorted() }
        if layer.opacity != 1 { out["opacity"] = (Double(layer.opacity) * 1000).rounded() / 1000 }
        if isLayerHost(layer), let id = CheckedKVC.get("contextId", of: layer) {
            out["context_id"] = id
        }
        // A layer above a CALayerHost (Chromium's flipped container) must cover its view: when it keeps an old size,
        // the page's pixels are pinned to its top, which then sits above or below the view's top.
        if depth > 0, !isLayerHost(layer), hostsPage(layer), let superlayer = layer.superlayer,
           abs(layer.frame.width - superlayer.bounds.width) > 0.5 || abs(layer.frame.height - superlayer.bounds.height) > 0.5
            || abs(layer.frame.minX) > 0.5 || abs(layer.frame.minY) > 0.5 {
            misfits.append(["owner": NSStringFromClass(type(of: owner)), "layer": NSStringFromClass(type(of: layer)),
                            "frame": rect(layer.frame), "superlayer_bounds": rect(superlayer.bounds)])
        }
        if depth < 5 {
            out["sublayers"] = (layer.sublayers ?? []).map { self.layer($0, owner: owner, depth: depth + 1, misfits: &misfits) }
        }
        return out
    }

    private static func isLayerHost(_ layer: CALayer) -> Bool {
        NSStringFromClass(type(of: layer)) == "CALayerHost"
    }

    private static func hostsPage(_ layer: CALayer) -> Bool {
        (layer.sublayers ?? []).contains { isLayerHost($0) || hostsPage($0) }
    }

    private static func rect(_ rect: CGRect) -> [Double] {
        [rect.minX, rect.minY, rect.width, rect.height].map { (Double($0) * 10).rounded() / 10 }
    }
}

extension InTreePageContainer {
    /// This page's `debug.layers` `page_views` row, less where it sits (the App adds its pane, or where it is parked):
    /// its frame in the window ([x, y, w, h]), its census and its geometry. Plain Foundation values.
    public var censusRow: [String: Any] {
        let frame = convert(bounds, to: nil)
        let census = inTreeCensus
        return ["frame_in_window": [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
                "rwhv_in_window": census.contentInWindow, "widget_drawing": Double(census.widgetDrawing),
                "geometry": inTreeGeometry]
    }

    /// ``InTreePageGeometry/report(_:)`` of this container as plain Foundation values (`debug.layers`
    /// `page_views[].geometry`, an object): the reply's own encode writes it, so the main actor encodes no JSON here.
    public var inTreeGeometry: [String: Any] {
        let report = InTreePageGeometry.report(self)
        return JSONSerialization.isValidJSONObject(report) ? report : [:]
    }
}
