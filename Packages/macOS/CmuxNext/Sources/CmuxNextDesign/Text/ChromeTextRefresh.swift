public import AppKit

/// A view whose own drawing reads ``ProcessFontSmoothing/chrome`` and must redraw after a live
/// change of `appearance.fontSmoothing`.
@MainActor
public protocol FontSmoothingRefreshable: AnyObject {
    func fontSmoothingDidChange()
}

public extension FontSmoothingRefreshable where Self: NSView {
    func fontSmoothingDidChange() {
        needsDisplay = true
    }
}

/// Draws the chrome text on screen again after ``ProcessFontSmoothing/chrome`` changes
/// (`appearance.fontSmoothing`, https://github.com/manaflow-ai/cmux/issues/44844).
///
/// ``ChromeLabel`` and ``ChromeTextLayer`` keep their glyph images per stem weight
/// (``GlyphMask/weight(of:smoothing:)``), which names the smoothing too, so each only needs to
/// look at its weight again: a label redraws in `updateLayer`, a text layer swaps to a kept image
/// or draws its line. Custom-drawn text views that conform to ``FontSmoothingRefreshable`` redraw
/// too. Nothing else changes: no layout, no color.
@MainActor
enum ChromeTextRefresh {
    /// Every ``ChromeLabel``, ``ChromeTextLayer``, and ``FontSmoothingRefreshable`` in the app's windows.
    static func all() {
        var seen = Set<ObjectIdentifier>()
        for window in NSApp?.windows ?? [] {
            if let rootView = window.contentView?.superview ?? window.contentView {
                refresh(rootView, seen: &seen)
            }
            if let rootLayer = window.contentView?.superview?.layer ?? window.contentView?.layer {
                refresh(rootLayer, seen: &seen)
            }
        }
    }

    /// The chrome text in `view` and every view under it, including non-layer-backed views that
    /// conform to ``FontSmoothingRefreshable``.
    static func refresh(_ view: NSView, seen: inout Set<ObjectIdentifier>) {
        let id = ObjectIdentifier(view)
        if seen.insert(id).inserted {
            if let label = view as? ChromeLabel {
                label.needsDisplay = true
            } else if let refreshable = view as? any FontSmoothingRefreshable {
                refreshable.fontSmoothingDidChange()
            }
        }
        for subview in view.subviews { refresh(subview, seen: &seen) }
    }

    /// The chrome text in `layer` and every layer under it (a ``ChromeLabel``'s layer has the
    /// label as its delegate).
    static func refresh(_ layer: CALayer) {
        var seen = Set<ObjectIdentifier>()
        refresh(layer, seen: &seen)
    }

    private static func refresh(_ layer: CALayer, seen: inout Set<ObjectIdentifier>) {
        if let label = layer.delegate as? ChromeLabel {
            if seen.insert(ObjectIdentifier(label)).inserted { label.needsDisplay = true }
        } else if let refreshable = layer.delegate as? any FontSmoothingRefreshable {
            if seen.insert(ObjectIdentifier(refreshable)).inserted { refreshable.fontSmoothingDidChange() }
        } else if let text = layer as? ChromeTextLayer {
            text.smoothingDidChange()
            return
        }
        for sublayer in layer.sublayers ?? [] { refresh(sublayer, seen: &seen) }
        if let mask = layer.mask { refresh(mask, seen: &seen) }
    }
}
