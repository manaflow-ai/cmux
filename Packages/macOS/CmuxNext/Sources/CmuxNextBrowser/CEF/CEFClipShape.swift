import AppKit
import CmuxNextDesign
import QuartzCore

/// The shape a Chromium page is limited to. The page is a child window, so
/// neither the pane's rounded clip nor the parent window's rounded corners
/// reach it; the fork masks it to this path (`-cmuxClipPath`, fork commit
/// "clip the embedded page to an embedder shape").
nonisolated enum CEFClipShape {
    static let allCorners: UInt = CACornerMask([.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]).rawValue

    /// A rounded rect in the host view's coordinates.
    struct RoundedRect: Hashable, Sendable {
        var rect: CGRect
        var radius: CGFloat
        var cornerMask: UInt = CEFClipShape.allCorners
    }

    /// Everything `path` is worked out from for one view: equal inputs give
    /// the same shape, so a reader keeps the last shape while they hold
    /// (`CEFHostView.clipShape`).
    nonisolated struct Inputs: Equatable, Sendable {
        var bounds: CGRect
        var clips: [RoundedRect]
        var cutouts: [CGRect]
        /// Rounded native UI over the page (the prompt and find bars, `CEFHostView.roundedOcclusions`).
        var roundedHoles: [RoundedRect]

        init(bounds: CGRect, clips: [RoundedRect], cutouts: [CGRect] = [], roundedHoles: [RoundedRect] = []) {
            self.bounds = bounds
            self.clips = clips
            self.cutouts = cutouts
            self.roundedHoles = roundedHoles
        }

        /// `view`'s bounds, the clips and cutouts of its ancestors, and its rounded holes now.
        @MainActor
        init(around view: CEFHostView) {
            let walked = CEFClipShape.walk(around: view)
            self.init(bounds: view.bounds, clips: walked.clips, cutouts: walked.cutouts,
                      roundedHoles: view.roundedOcclusions)
        }

        var path: CGPath? { CEFClipShape.path(bounds: bounds, clips: clips, cutouts: cutouts, roundedHoles: roundedHoles) }
    }

    /// `bounds` intersected with every clip that cuts into it (a rounded
    /// corner, or a clip that does not hold all of `bounds`), or nil
    /// when none does (the page is a plain rectangle and the fork's
    /// visible-rect clip is enough). A page clipped away entirely gets an
    /// empty shape, so it shows nowhere. `cutouts` are left out of it (a pane
    /// in front covering a corner of this one, `cutouts(around:)`), and so are
    /// `roundedHoles` with their corners: the page shows around a rounded bar's
    /// corners, where a square occlusion rect would show the pane ground. The
    /// fork routes the mouse to the parent window outside this shape too.
    static func path(bounds: CGRect, clips: [RoundedRect], cutouts: [CGRect] = [], roundedHoles: [RoundedRect] = []) -> CGPath? {
        guard !bounds.isEmpty else { return nil }
        var shape: CGPath?
        for clip in clips where cutsCorner(of: clip, into: bounds) || cutsSide(of: clip, into: bounds) {
            guard !clip.rect.intersection(bounds).isEmpty else { return CGPath(rect: .zero, transform: nil) }
            shape = (shape ?? CGPath(rect: bounds, transform: nil)).intersection(roundedPath(for: clip))
        }
        for cutout in cutouts {
            let hole = cutout.intersection(bounds)
            guard !hole.isNull, hole.width > 0.01, hole.height > 0.01 else { continue }
            shape = (shape ?? CGPath(rect: bounds, transform: nil)).subtracting(CGPath(rect: hole, transform: nil))
        }
        for hole in roundedHoles {
            let overlap = hole.rect.intersection(bounds)
            guard !overlap.isNull, overlap.width > 0.01, overlap.height > 0.01 else { continue }
            let radius = min(hole.radius, min(hole.rect.width, hole.rect.height) / 2)
            shape = (shape ?? CGPath(rect: bounds, transform: nil))
                .subtracting(CGPath(roundedRect: hole.rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        }
        guard let shape else { return nil }
        return shape.boundingBoxOfPath.isEmpty ? CGPath(rect: .zero, transform: nil) : shape
    }

    /// Whether `path` shows nothing of the page: a page clipped away entirely.
    static func showsNothing(_ path: CGPath?) -> Bool {
        path?.boundingBoxOfPath.isEmpty == true
    }

    /// Whether `clip` leaves part of `bounds` out past one of its sides: the
    /// column strip's clip on a pane that scrolled under a docked column or
    /// past the strip's edge, or the rounded main pane's straight edge across a
    /// page wider than it, whose corners may not reach the page. The page is a child window, so
    /// this layer mask never reaches it and the fork's visible-rect clip does
    /// not see masks.
    static func cutsSide(of clip: RoundedRect, into bounds: CGRect) -> Bool {
        !clip.rect.insetBy(dx: -0.5, dy: -0.5).contains(bounds)
    }

    /// Rounded rect path honoring per-corner `cornerMask` (unmasked corners stay square).
    private static func roundedPath(for clip: RoundedRect) -> CGPath {
        let radius = min(clip.radius, min(clip.rect.width, clip.rect.height) / 2)
        guard radius > 0 else { return CGPath(rect: clip.rect, transform: nil) }
        var path = CGPath(roundedRect: clip.rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        guard clip.cornerMask != allCorners else { return path }
        let mask = CACornerMask(rawValue: clip.cornerMask)
        let r = clip.rect
        if !mask.contains(.layerMinXMinYCorner) { path = path.union(CGPath(rect: CGRect(x: r.minX, y: r.minY, width: radius, height: radius), transform: nil)) }
        if !mask.contains(.layerMaxXMinYCorner) { path = path.union(CGPath(rect: CGRect(x: r.maxX - radius, y: r.minY, width: radius, height: radius), transform: nil)) }
        if !mask.contains(.layerMinXMaxYCorner) { path = path.union(CGPath(rect: CGRect(x: r.minX, y: r.maxY - radius, width: radius, height: radius), transform: nil)) }
        if !mask.contains(.layerMaxXMaxYCorner) { path = path.union(CGPath(rect: CGRect(x: r.maxX - radius, y: r.maxY - radius, width: radius, height: radius), transform: nil)) }
        return path
    }

    /// Maps a layer's `maskedCorners` into a target view's coordinate space when Y-flip differs.
    private static func mapCorners(_ mask: CACornerMask, flippedDifference: Bool) -> UInt {
        guard flippedDifference else { return mask.rawValue }
        var swapped: CACornerMask = []
        if mask.contains(.layerMinXMinYCorner) { swapped.insert(.layerMinXMaxYCorner) }
        if mask.contains(.layerMaxXMinYCorner) { swapped.insert(.layerMaxXMaxYCorner) }
        if mask.contains(.layerMinXMaxYCorner) { swapped.insert(.layerMinXMinYCorner) }
        if mask.contains(.layerMaxXMaxYCorner) { swapped.insert(.layerMaxXMinYCorner) }
        return swapped.rawValue
    }

    /// Whether one of `clip`'s active rounded corner squares overlaps `bounds`.
    static func cutsCorner(of clip: RoundedRect, into bounds: CGRect) -> Bool {
        let radius = min(clip.radius, min(clip.rect.width, clip.rect.height) / 2)
        guard radius > 0.01 else { return false }
        let mask = CACornerMask(rawValue: clip.cornerMask)
        let r = clip.rect
        func hits(_ bit: CACornerMask, x: CGFloat, y: CGFloat) -> Bool {
            guard mask.contains(bit) else { return false }
            let overlap = CGRect(x: x, y: y, width: radius, height: radius).intersection(bounds)
            return !overlap.isNull && overlap.width > 0.01 && overlap.height > 0.01
        }
        return hits(.layerMinXMinYCorner, x: r.minX, y: r.minY)
            || hits(.layerMaxXMinYCorner, x: r.maxX - radius, y: r.minY)
            || hits(.layerMinXMaxYCorner, x: r.minX, y: r.maxY - radius)
            || hits(.layerMaxXMaxYCorner, x: r.maxX - radius, y: r.maxY - radius)
    }

    /// The cutouts the column strip's mask carries on an ancestor
    /// (`StripClipMaskLayer.cutouts`, `PaneHostView.setStripClip`), in
    /// `view`'s coordinates.
    @MainActor
    static func cutouts(around view: NSView) -> [CGRect] {
        walk(around: view).cutouts
    }

    /// Radius of a window's own corners (`NSWindow.frameCornerRadius`).
    @MainActor
    static func windowCornerRadius(_ window: NSWindow) -> CGFloat {
        window.frameCornerRadius
    }

    /// Clips around `view`: every ancestor whose layer clips with a corner
    /// radius (the layout's pane clip) or a plain rectangular mask (the column
    /// strip's clip, `PaneHostView.setStripClip`), the window's corners, and
    /// the square region the square-clipping ancestors and the window leave
    /// visible, when `view` reaches past it. Rects are in `view`'s coordinates.
    ///
    /// The square region keeps a page inside its screen and window while a
    /// layout spring carries its pane past them (Leo 2026-10-20: the chat's
    /// side panel drew past the window's right edge as it opened); at rest it
    /// holds all of `view` and adds nothing.
    @MainActor
    static func clips(around view: NSView) -> [RoundedRect] {
        walk(around: view).clips
    }

    /// Walks `view`'s ancestor chain once to collect clips, strip-mask cutouts, and (when `visibleInWindow`
    /// is provided) the fork's clipped visible rect in window coordinates.
    @MainActor
    static func walk(around view: NSView, visibleInWindow initialVisible: CGRect? = nil)
        -> (clips: [RoundedRect], cutouts: [CGRect], visibleInWindow: CGRect)
    {
        var clips: [RoundedRect] = []
        var cutouts: [CGRect] = []
        var visible: CGRect?
        var visibleInWindow = initialVisible ?? .zero
        let trackVisible = initialVisible != nil
        let viewFlipped = view.isFlipped
        let window = view.window
        let contentView = window?.contentView
        var ancestor = view.superview
        while let current = ancestor {
            let layer = current.layer
            let masksToBounds = layer?.masksToBounds == true
            if trackVisible, !visibleInWindow.isEmpty {
                if current is NSClipView || current === contentView || current.superview == nil
                    || masksToBounds || current.clipsToBounds {
                    visibleInWindow = visibleInWindow.intersection(current.convert(current.bounds, to: nil))
                }
            }
            if let layer, masksToBounds {
                let rect = view.convert(current.bounds, from: current)
                if layer.cornerRadius > 0 {
                    let corners = mapCorners(layer.maskedCorners, flippedDifference: current.isFlipped != viewFlipped)
                    clips.append(RoundedRect(rect: rect, radius: layer.cornerRadius, cornerMask: corners))
                } else {
                    visible = visible.map { $0.intersection(rect) } ?? rect
                }
            }
            if let mask = layer?.mask {
                let name = mask.name
                if name == CALayer.cmuxStripClipName {
                    clips.append(RoundedRect(rect: view.convert(mask.frame, from: current), radius: mask.cornerRadius, cornerMask: allCorners))
                    if let rects = (mask as? StripClipMaskLayer)?.cutouts {
                        for r in rects { cutouts.append(view.convert(r, from: current)) }
                    }
                } else if name == CALayer.cmuxCardClipName {
                    let corners = mapCorners(mask.maskedCorners, flippedDifference: current.isFlipped != viewFlipped)
                    clips.append(RoundedRect(rect: view.convert(mask.frame, from: current), radius: mask.cornerRadius, cornerMask: corners))
                }
            }
            ancestor = current.superview
        }
        if let window {
            let rect = view.convert(CGRect(origin: .zero, size: window.frame.size), from: nil)
            visible = visible.map { $0.intersection(rect) } ?? rect
            let radius = windowCornerRadius(window)
            if radius > 0 {
                clips.append(RoundedRect(rect: rect, radius: radius))
            }
        }
        if let visible, !visible.insetBy(dx: -0.5, dy: -0.5).contains(view.bounds) {
            clips.append(RoundedRect(rect: visible.isNull ? .zero : visible, radius: 0))
        }
        return (clips, cutouts, visibleInWindow)
    }
}
