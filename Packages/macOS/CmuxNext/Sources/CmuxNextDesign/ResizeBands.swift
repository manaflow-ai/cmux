public import AppKit
import ObjectiveC
import CmuxNextDesignTokens

/// The resize handles' bands of one window, so a scroller knows where a handle has priority over it.
///
/// A scroll view's edge scroller and a resize handle (the sidebar's, a pane divider's) can share
/// columns. The rule (Leo 2026-11-22: "when you're near the thumb and the sliding repositioner, it
/// gets confused and sometimes goes to the thumb instead of the dragger"): a press inside a handle's
/// band always resizes, whatever the scroller shows. Each handle registers its view with its window
/// (the window keeps the set, no global state); a ``ThinScroller`` leaves the part of its grab zone
/// under a band to the handle, for the press and for the pointer (it does not widen the knob there),
/// so both answer the same columns.
@MainActor
public final class ResizeBands {
    private let bands = NSHashTable<NSView>.weakObjects()
    /// The association's key: this class's own address, no stored global.
    private static var key: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(ResizeBands.self as AnyObject).toOpaque()) }

    private static func of(_ window: NSWindow) -> ResizeBands {
        if let made = objc_getAssociatedObject(window, key) as? ResizeBands { return made }
        let made = ResizeBands()
        objc_setAssociatedObject(window, key, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return made
    }

    /// Registers `band`, a view whose bounds are a resize handle's hit area, with its window.
    /// Call it from `viewDidMoveToWindow`; weak and idempotent.
    public static func register(_ band: NSView) {
        guard let window = band.window else { return }
        of(window).bands.add(band)
    }

    /// A shown, registered band of `window` covers `windowPoint` (half-open, as `CGRect.contains`).
    /// The rule is cmux-design-core's (`window.resizeBandsClaim`); this reads the bands.
    public static func claims(_ windowPoint: CGPoint, in window: NSWindow) -> Bool {
        guard let set = objc_getAssociatedObject(window, key) as? ResizeBands else { return false }
        // A non-finite point or frame (JSON has neither) contains nothing, as `CGRect.contains` answers.
        guard windowPoint.x.isFinite, windowPoint.y.isFinite else { return false }
        let bands = set.bands.allObjects.compactMap { band -> Band? in
            let frame = band.convert(band.bounds, to: nil)
            guard [frame.origin.x, frame.origin.y, frame.width, frame.height].allSatisfy(\.isFinite) else { return nil }
            return Band(window: band.window.map(WindowPressRouter.id), hidden: band.isHiddenOrHasHiddenAncestor,
                        frame: Rect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height))
        }
        return DesignCore().value("window.resizeBandsClaim", ClaimRequest(
            bands: bands, window: WindowPressRouter.id(window), point: Point(x: windowPoint.x, y: windowPoint.y)), else: false)
    }
}

// MARK: The op's shapes (cmux-design-core `window::press`)

extension ResizeBands {
    struct Rect: Encodable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    struct Point: Encodable {
        var x: Double
        var y: Double
    }

    struct Band: Encodable {
        /// The band's window (0 for none: no window has that id, so the band claims nothing, as before).
        var window: UInt64
        var hidden: Bool
        var frame: Rect

        init(window: UInt64?, hidden: Bool, frame: Rect) {
            self.window = window ?? 0
            self.hidden = hidden
            self.frame = frame
        }
    }

    struct ClaimRequest: Encodable {
        var bands: [Band]
        var window: UInt64
        var point: Point
    }
}
