import AppKit
import CmuxNextDesign

extension SidebarNoticeCardView {
    /// A list line's mark.
    static let bullet = "• "

    static func bulletParagraphStyle(for font: NSFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.headIndent = ceil((bullet as NSString).size(withAttributes: [.font: font]).width)
        style.lineBreakMode = .byWordWrapping
        return (style.copy() as? NSParagraphStyle) ?? style
    }

    /// `line` after its bullet with a hanging indent (reuses the card's cached paragraph style for the current font).
    func bulleted(_ line: String) -> NSAttributedString {
        let font = Typography.cardBody
        let style: NSParagraphStyle
        if let cached = cachedBulletStyle, cached.font == font {
            style = cached.style
        } else {
            style = Self.bulletParagraphStyle(for: font)
            cachedBulletStyle = (font, style)
        }
        return NSAttributedString(string: Self.bullet + line, attributes: [.font: font, .paragraphStyle: style])
    }

    /// `line` after its bullet with a hanging indent: a wrapped line starts under the text, not under the bullet.
    static func bulleted(_ line: String) -> NSAttributedString {
        let font = Typography.cardBody
        return NSAttributedString(string: bullet + line, attributes: [.font: font, .paragraphStyle: bulletParagraphStyle(for: font)])
    }
}
