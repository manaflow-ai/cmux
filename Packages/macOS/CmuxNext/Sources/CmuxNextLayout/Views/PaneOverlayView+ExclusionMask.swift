import AppKit
import QuartzCore

extension PaneOverlayView {
    /// Applies dock/front-pane exclusion `rects` to `layer` while preserving any active `PaneHoleMaskLayer` cutout
    /// chained for pane commit motion (avoiding dual-parenting inside a disabled-actions transaction).
    func applyExclusionMask(_ rects: [CGRect], on layer: CALayer) {
        guard !rects.isEmpty else {
            if let shape = layer.mask as? CAShapeLayer, let hole = shape.mask as? PaneHoleMaskLayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                shape.mask = nil
                hole.frame = layer.bounds
                layer.mask = hole
                CATransaction.commit()
            } else if !(layer.mask is PaneHoleMaskLayer), layer.mask != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.mask = nil
                CATransaction.commit()
            }
            return
        }
        let existingHole = (layer.mask as? PaneHoleMaskLayer) ?? ((layer.mask as? CAShapeLayer)?.mask as? PaneHoleMaskLayer)
        let mask: CAShapeLayer = (layer.mask as? CAShapeLayer) ?? {
            let made = CAShapeLayer()
            made.actions = [
                "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                "path": NSNull(), "fillRule": NSNull(), "mask": NSNull(),
            ]
            return made
        }()
        // Subtracted, not even-odd: a docked column and a pane in front can overlap.
        let path = rects.reduce(CGPath(rect: bounds, transform: nil)) { $0.subtracting(CGPath(rect: $1, transform: nil)) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.fillRule = .nonZero
        mask.frame = bounds
        mask.path = path
        if let existingHole {
            if layer.mask === existingHole { layer.mask = nil }
            existingHole.frame = CGRect(origin: .zero, size: bounds.size)
            if mask.mask !== existingHole { mask.mask = existingHole }
        }
        if layer.mask !== mask { layer.mask = mask }
        CATransaction.commit()
    }
}
