import AppKit
import CmuxNextDesign
import QuartzCore

/// The browser profile dot of a tab whose profile differs from the one its
/// workspace gives new tabs (plans/cmux-next/data-model.md section 5).
extension TabCell {
    static let profileDotSize: CGFloat = 6

    func updateProfileBadge() {
        guard item.profileBadge != nil else {
            profileLayer?.removeFromSuperlayer()
            profileLayer = nil
            return
        }
        let dot = profileLayer ?? {
            let dot = CALayer()
            dot.actions = Self.noActions
            dot.cornerRadius = Self.profileDotSize / 2
            layer.addSublayer(dot)
            profileLayer = dot
            return dot
        }()
        themeScope.perform { applyProfileDotColors() }
    }

    /// theme-scoped: callers run it inside `themeScope.perform`.
    /// A colored profile fills the dot; a profile without a color draws a
    /// ring, so it never reads as the unread dot.
    func applyProfileDotColors() {
        guard let dot = profileLayer else { return }
        if let color = item.profileBadge?.color {
            dot.backgroundColor = color.markColor.cgColor
            dot.borderWidth = 0
        } else {
            // A ring; with appearance.borders none a faint fill instead
            // (still unlike the solid unread dot).
            dot.backgroundColor = Borders.drawsLines ? nil : Palette.textTertiary.withAlphaComponent(0.45).cgColor
            dot.borderWidth = Metrics.lineWidth(1)
            dot.borderColor = Palette.textTertiary.cgColor
        }
    }

    /// Places the dot at the end of the title area when the title keeps a
    /// few characters; returns where the title must end. On hover transitions
    /// (`animated`), glides the dot smoothly as the close button appears/hides
    /// instead of snapping it.
    func layoutProfileBadge(titleX: CGFloat, titleEnd: CGFloat, midY: CGFloat, animated: Bool = false) -> CGFloat {
        guard let profileLayer else { return titleEnd }
        let size = Self.profileDotSize
        let wasPlaced = profileLayer.bounds.size.width > 0
        let wasOpacity = (Motion.tabs.presentationValue(profileLayer, "opacity") as? NSNumber)?.floatValue ?? profileLayer.opacity
        let wasPosition = (Motion.tabs.presentationValue(profileLayer, "position") as? NSValue)?.pointValue ?? profileLayer.position

        guard titleEnd - titleX - size - Metrics.space2 >= 48 else {
            if animated, wasOpacity > 0 {
                Motion.tabs.set(profileLayer, "opacity", to: Float(0), fade: .hover, from: wasOpacity)
            } else {
                profileLayer.removeAnimation(forKey: "opacity")
                profileLayer.removeAnimation(forKey: "position")
                profileLayer.opacity = 0
            }
            return titleEnd
        }

        let targetFrame = CGRect(x: pixel(titleEnd - size), y: pixel(midY - size / 2), width: size, height: size)
        let targetPosition = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        profileLayer.bounds = CGRect(origin: .zero, size: targetFrame.size)

        if animated, wasPlaced, wasOpacity > 0, wasPosition != targetPosition {
            Motion.tabs.set(profileLayer, "position", to: NSValue(point: targetPosition), spring: .move, from: NSValue(point: wasPosition))
        } else {
            profileLayer.removeAnimation(forKey: "position")
            profileLayer.position = targetPosition
        }

        if animated, wasPlaced, wasOpacity < 1 {
            Motion.tabs.set(profileLayer, "opacity", to: Float(1), fade: .hover, from: wasOpacity)
        } else {
            profileLayer.removeAnimation(forKey: "opacity")
            profileLayer.opacity = 1
        }
        return titleEnd - size - Metrics.space2
    }
}
