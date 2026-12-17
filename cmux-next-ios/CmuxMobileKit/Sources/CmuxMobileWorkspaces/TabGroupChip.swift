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

    var body: some View {
        HStack(spacing: 8) {
            if let icon = group.icon { TabGroupIcon(icon: icon) }
            Text(group.displayName)
        }
            .font(.system(size: 26, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Self.color(group.color), in: .capsule)
            .accessibilityLabel(PlainCopy.inTabGroup(group.displayName))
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
