import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// The small machine label of a tab whose terminal runs on another machine (plans/cmux-next/data-model.md
/// 1.2b): quiet (textTertiary), or the color the person picked for that machine (`appearance.machineColors`).
/// A Cloud chat draws a cloud glyph in that color instead of its lease's name (#45952).
extension TabCell {
    static let machineIconSize: CGFloat = 12

    func updateMachineBadge() {
        guard let badge = item.machineBadge, !badge.isEmpty, item.machineBadgeIcon == nil else {
            machineLayer?.removeFromSuperlayer()
            machineLayer = nil
            updateMachineIcon()
            return
        }
        machineIconLayer?.removeFromSuperlayer()
        machineIconLayer = nil
        let label = machineLayer ?? {
            let label = ChromeTextLayer()
            label.actions = Self.noActions
            label.contentsScale = scale
            layer.addSublayer(label)
            machineLayer = label
            return label
        }()
        let font = Typography.caption
        if label.font != font { label.font = font }
        if label.string != badge { label.string = badge }
        themeScope.perform {
            let nextColor = item.machineBadgeColor.cgColor
            if label.foregroundColor != nextColor { label.foregroundColor = nextColor }
        }
    }

    /// The badge as a glyph (`TabItem.machineBadgeIcon`, a Cloud chat's cloud), in the badge's color.
    private func updateMachineIcon() {
        guard item.machineBadgeIcon != nil else {
            machineIconLayer?.removeFromSuperlayer()
            machineIconLayer = nil
            return
        }
        if machineIconLayer == nil {
            let icon = CALayer()
            icon.actions = Self.noActions
            icon.contentsGravity = .resizeAspect
            layer.addSublayer(icon)
            machineIconLayer = icon
        }
        themeScope.perform { applyMachineIcon() }
    }

    /// theme-scoped: callers run it inside `themeScope.perform`.
    func applyMachineIcon() {
        guard let icon = machineIconLayer, let name = item.machineBadgeIcon else { return }
        if icon.contentsScale != scale { icon.contentsScale = scale }
        let nextImage = TabPackIconCache.shared.image(name: name, tint: item.machineBadgeColor, size: Self.machineIconSize, scale: scale)
        if (icon.contents as AnyObject?) !== (nextImage as AnyObject?) { icon.contents = nextImage }
    }

    /// Places the machine badge at the end of the title area when the title
    /// keeps at least a few characters; returns where the title must end.
    func layoutMachineBadge(titleX: CGFloat, titleEnd: CGFloat, midY: CGFloat) -> CGFloat {
        if let machineIconLayer {
            let size = Self.machineIconSize
            guard titleEnd - titleX - size - Metrics.space2 >= 48 else {
                if machineIconLayer.opacity != 0 { machineIconLayer.opacity = 0 }
                return titleEnd
            }
            let nextFrame = CGRect(x: pixel(titleEnd - size), y: pixel(midY - size / 2), width: size, height: size)
            if machineIconLayer.frame != nextFrame { machineIconLayer.frame = nextFrame }
            if machineIconLayer.opacity != 1 { machineIconLayer.opacity = 1 }
            return titleEnd - size - Metrics.space2
        }
        guard let machineLayer else { return titleEnd }
        let font = Typography.caption
        if machineLayer.font != font { machineLayer.font = font }
        let width = min(ceil(machineLayer.textWidth), 56)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        guard titleEnd - titleX - width - Metrics.space2 >= 64 else {
            if machineLayer.opacity != 0 { machineLayer.opacity = 0 }
            return titleEnd
        }
        let nextFrame = CGRect(x: pixel(titleEnd - width), y: pixel(midY - lineHeight / 2), width: width, height: lineHeight)
        if machineLayer.frame != nextFrame { machineLayer.frame = nextFrame }
        if machineLayer.opacity != 1 { machineLayer.opacity = 1 }
        return titleEnd - width - Metrics.space2
    }
}

extension TabItem {
    /// The badge's color: the person's pick for the machine as text on the tab
    /// (MachineColor.pickedRowTextColor), from its own name when the badge shows another, else
    /// textTertiary. Theme-scoped: read it inside `themeScope.perform`.
    @MainActor var machineBadgeColor: NSColor {
        MachineColor(name: machineName ?? machineBadge ?? "").pickedRowTextColor ?? Palette.textTertiary
    }
}
