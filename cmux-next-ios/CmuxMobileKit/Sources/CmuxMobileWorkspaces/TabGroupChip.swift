#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// A tab group's name on its member's card, in the group's color (the Mac's group chip).
struct TabGroupChip: View {
    let group: WorkspaceTab.TabGroupRef
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            if let icon = group.icon { TabGroupIcon(icon: icon) }
            Text(group.displayName)
        }
            .font(.system(size: 26, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(Self.ink(on: group.color, dark: colorScheme == .dark))
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Self.color(group.color), in: .capsule)
            .accessibilityLabel(PlainCopy.inTabGroup(group.displayName))
    }

    /// The name's color on the chip: white, as before, unless white reads below 3:1 on the group's
    /// color (WCAG's floor for large text), then black. White on yellow was 1.5:1, on green, cyan
    /// and orange about 2.2:1; a light custom color was as bad.
    static func ink(on token: String, dark: Bool) -> Color {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        return whiteContrast(on: UIColor(color(token)).resolvedColor(with: traits)) >= 3 ? .white : .black
    }

    /// White's contrast ratio on `fill` (WCAG 2 relative luminance).
    static func whiteContrast(on fill: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard fill.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 21 }
        func linear(_ c: CGFloat) -> CGFloat {
            let c = min(max(c, 0), 1)
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        return 1.05 / (luminance + 0.05)
    }

    /// The nine Mac group colors, or a custom `#RRGGBB`.
    static func color(_ token: String) -> Color {
        switch token {
        case "blue": return Color.blue
        case "red": return Color.red
        case "yellow": return Color.yellow
        case "green": return Color.green
        case "pink": return Color.pink
        case "purple": return Color.purple
        case "cyan": return Color.cyan
        case "orange": return Color.orange
        default:
            if token.hasPrefix("#"), token.count == 7, let value = UInt32(token.dropFirst(), radix: 16) {
                return Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
            }
            return Color.gray
        }
    }
}
#endif
