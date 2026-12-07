import AppKit
import CmuxNextDesign
import QuartzCore

extension NSView {
    /// Fades the view's trailing `occlusion` (and optional leading `leadingOcclusion`) out with an alpha mask, so it
    /// works over every theme and translucent backdrop: clear under workspace row hover controls, with a `fade` ramp
    /// beside them (Lawrence 2026-10-11, cx-qno.22: "Overlay with fade"). Zero removes the mask.
    func setTrailingFade(occlusion: CGFloat, fade: CGFloat, animated: Bool = false,
                         leadingOcclusion: CGFloat = 0, token: MotionFade = .hover) {
        guard let layer else { return }
        let current = layer.mask as? CAGradientLayer
        let hasLeading = leadingOcclusion > 0.5
        let hasTrailing = occlusion > 0.5
        let open: [NSNumber] = [0, 0, 1, 1]
        guard bounds.width > 0, hasLeading || hasTrailing || (animated && current != nil) else {
            layer.mask = nil
            return
        }
        let mask = current ?? CAGradientLayer()
        mask.actions = ["bounds": NSNull(), "position": NSNull(), "locations": NSNull(), "colors": NSNull()]
        mask.frame = layer.bounds
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        let trailClear = hasTrailing ? max(0, bounds.width - occlusion) : bounds.width
        let trailStart = hasTrailing ? max(0, trailClear - fade) : bounds.width
        let leadClear = hasLeading ? min(bounds.width, leadingOcclusion) : 0
        let leadEnd = hasLeading ? min(trailStart, leadClear + min(fade, max(trailStart - leadClear, 0) * 0.5)) : 0
        let locations: [NSNumber] = (hasLeading || hasTrailing)
            ? [NSNumber(value: Double(leadClear / bounds.width)), NSNumber(value: Double(leadEnd / bounds.width)),
               NSNumber(value: Double(trailStart / bounds.width)), NSNumber(value: Double(trailClear / bounds.width))]
            : open
        if animated {
            if mask.locations != locations {
                Motion.sidebar.set(mask, "locations", to: locations, fade: token, from: current == nil ? open : nil)
            }
        } else {
            mask.removeAnimation(forKey: "locations")
            mask.locations = locations
        }
        layer.mask = mask
    }
}
