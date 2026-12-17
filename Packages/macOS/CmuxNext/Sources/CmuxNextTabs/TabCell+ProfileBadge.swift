import AppKit
import CmuxNextDesign
import QuartzCore

/// The browser profile dot of a tab whose profile differs from the one its
/// workspace gives new tabs (plans/cmux-next/data-model.md section 5). Only a
/// profile with a color draws one: a colorless profile draws no mark (Leo
/// 2026-12-15: "why is there this empty dot circle on the right in the chief
/// web page tabs? should we remove them?"); its name stays in the hover card
/// and in VoiceOver, which read `item.profileBadge`.
extension TabCell {
    static let profileDotSize: CGFloat = 6

    func updateProfileBadge() {
        guard item.profileBadge?.color != nil else {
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
    /// Fills the dot with the profile's color.
    func applyProfileDotColors() {
        guard let dot = profileLayer, let color = item.profileBadge?.color else { return }
        dot.backgroundColor = color.markColor.cgColor
    }

    /// Places the dot at the end of the title area when the title keeps a
    /// few characters; returns where the title must end.
    func layoutProfileBadge(titleX: CGFloat, titleEnd: CGFloat, midY: CGFloat) -> CGFloat {
        guard let profileLayer else { return titleEnd }
        let size = Self.profileDotSize
        guard titleEnd - titleX - size - Metrics.space2 >= 48 else {
            profileLayer.opacity = 0
            return titleEnd
        }
        profileLayer.frame = CGRect(x: pixel(titleEnd - size), y: pixel(midY - size / 2), width: size, height: size)
        profileLayer.opacity = 1
        return titleEnd - size - Metrics.space2
    }
}
