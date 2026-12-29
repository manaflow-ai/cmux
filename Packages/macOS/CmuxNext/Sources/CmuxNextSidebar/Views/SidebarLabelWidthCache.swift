import AppKit
import CmuxNextDesign

/// Per-row width cache for a single-line sidebar label (`WorkspaceRowView.timeLabel`),
/// avoiding per-layout `attributedStringValue.size().width` and `intrinsicContentSize`
/// CoreText calls during 120 Hz sidebar scroll and resize passes.
@MainActor
struct SidebarLabelWidthCache {
    private(set) var cached: (text: String, font: NSFont, inset: CGFloat, width: CGFloat)?

    mutating func width(for label: ChromeLabel, inset: CGFloat) -> CGFloat {
        let text = label.stringValue
        let font = label.font ?? SidebarStyle.subtitleFont
        if let cached, cached.text == text, cached.font == font, cached.inset == inset {
            return cached.width
        }
        let measured = ceil(max(
            label.intrinsicContentSize.width,
            (text as NSString).size(withAttributes: [.font: font]).width + 2 * inset
        ))
        cached = (text, font, inset, measured)
        return measured
    }
}
