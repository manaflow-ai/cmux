import AppKit
import CmuxAgentBrands

/// The surfaces the marks sit on, one band per rule: the agent menu, a tab strip, and the marks on a 1x screen.
extension MarkPaddingSheet {
    /// The agent menu's rows, as the composer's @ menu lists chats and tools.
    static let menuRows: [(brand: AgentBrandID, title: String)] = [
        (.claude, "Claude Code"), (.antigravity, "Antigravity"), (.openai, "Codex"), (.gemini, "Gemini CLI"),
        (.computerUse, "Computer Use"), (.browserUse, "Browser Use"),
    ]

    /// A tab per harness; the first is the selected tab.
    static let tabs: [(brand: AgentBrandID, title: String)] = [
        (.claude, "Claude Code"), (.openai, "Codex"), (.gemini, "Gemini CLI"), (.opencode, "OpenCode"), (.pi, "Pi"),
        (.cursor, "Cursor"), (.antigravity, "Antigravity"), (.openclaw, "OpenClaw"),
    ]

    /// The marks drawn pixel by pixel: the thin, the dense, the pointed and the round.
    static let pixelMarks: [AgentBrandID] = [
        .claude, .openai, .gemini, .antigravity, .opencode, .pi, .cursor, .openclaw, .copilot, .grok, .kiro, .qwen,
        .deepseek, .aider, .computerUse, .browserUse,
    ]

    static let menuRowHeight: CGFloat = 26
    static let tabWidth: CGFloat = 122
    static let bandHeight: CGFloat = 176
    static let titleWidth: CGFloat = 168
    static let menuWidth: CGFloat = 250

    /// One band per rule: its name and axis, the agent menu (14 pt, brand colors), a tab strip (15 pt, the tab's
    /// tint), then the marks at 14 px and 15 px as a 1x screen draws them, each pixel shown doubled.
    func mocks() -> CGImage? {
        let right = 16 + Self.titleWidth + Self.menuWidth + 18
        let size = CGSize(width: right + CGFloat(Self.tabs.count) * Self.tabWidth + 8 + 16,
                          height: 12 + CGFloat(rules.count) * (Self.bandHeight + 12))
        guard let canvas = MarkPaddingCanvas(size: size, dark: dark, scale: scale) else { return nil }
        for (index, rule) in rules.enumerated() {
            let top = 12 + CGFloat(index) * (Self.bandHeight + 12)
            canvas.write(rule.title, at: CGPoint(x: 16, y: top + 8), size: 13, weight: .semibold)
            canvas.write(rule.axis, at: CGPoint(x: 16, y: top + 27), size: 10, alpha: 0.55)
            drawMenu(rule, on: canvas, frame: CGRect(x: 16 + Self.titleWidth, y: top + 4, width: Self.menuWidth,
                                                     height: CGFloat(Self.menuRows.count) * Self.menuRowHeight + 8))
            drawTabs(rule, on: canvas, origin: CGPoint(x: right, y: top + 4))
            canvas.write("14 pt brand on a 1x screen, each pixel doubled", at: CGPoint(x: right, y: top + 50), size: 9, alpha: 0.5)
            canvas.write("15 pt tint (tab) on a 1x screen, each pixel doubled", at: CGPoint(x: right, y: top + 106), size: 9, alpha: 0.5)
            for (place, brand) in Self.pixelMarks.enumerated() {
                let x = right + CGFloat(place) * 40
                drawPixels(brand, rule: rule, on: canvas, origin: CGPoint(x: x, y: top + 66), pixels: 14, style: .brand, legacyFill: 1)
                drawPixels(brand, rule: rule, on: canvas, origin: CGPoint(x: x, y: top + 122), pixels: 15, style: .mono, legacyFill: 0.82)
            }
        }
        return canvas.image()
    }

    /// A popup menu: a rounded panel, the second row highlighted, each row a 14 pt mark and its name.
    private func drawMenu(_ rule: MarkPaddingRule, on canvas: MarkPaddingCanvas, frame: CGRect) {
        let context = canvas.context
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.setFillColor(dark ? NSColor(white: 0.19, alpha: 1).cgColor : NSColor.white.cgColor)
        context.fillPath()
        context.addPath(CGPath(roundedRect: frame.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.12 : 0.1))
        context.setLineWidth(0.5)
        context.strokePath()
        for (index, row) in Self.menuRows.enumerated() {
            let rowRect = CGRect(x: frame.minX + 4, y: frame.minY + 4 + CGFloat(index) * Self.menuRowHeight,
                                 width: frame.width - 8, height: Self.menuRowHeight - 2)
            if index == 1 {
                context.addPath(CGPath(roundedRect: rowRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
                context.setFillColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.1 : 0.06))
                context.fillPath()
            }
            let slot = CGRect(x: rowRect.minX + 8, y: rowRect.minY + 5, width: 14, height: 14)
            bench.draw(row.brand, rule: rule, in: context, slot: slot, style: .brand, dark: dark, tint: canvas.tint,
                       pixelsPerPoint: scale)
            canvas.write(row.title, at: CGPoint(x: slot.maxX + 8, y: rowRect.midY - 8.5), size: 13)
        }
    }

    /// A tab strip: the first tab selected on its pill, each tab a 15 pt mark in the tab's tint and its title.
    private func drawTabs(_ rule: MarkPaddingRule, on canvas: MarkPaddingCanvas, origin: CGPoint) {
        let context = canvas.context
        let strip = CGRect(x: origin.x, y: origin.y, width: CGFloat(Self.tabs.count) * Self.tabWidth + 8, height: 36)
        context.addPath(CGPath(roundedRect: strip, cornerWidth: 9, cornerHeight: 9, transform: nil))
        context.setFillColor(NSColor(white: dark ? 0.16 : 0.91, alpha: 1).cgColor)
        context.fillPath()
        for (index, tab) in Self.tabs.enumerated() {
            let pill = CGRect(x: strip.minX + 4 + CGFloat(index) * Self.tabWidth, y: strip.minY + 4,
                              width: Self.tabWidth - 3, height: 28)
            let active = index == 0
            if active {
                context.addPath(CGPath(roundedRect: pill, cornerWidth: 7, cornerHeight: 7, transform: nil))
                context.setFillColor(NSColor(white: dark ? 0.27 : 1, alpha: 1).cgColor)
                context.fillPath()
            }
            // 6.5 pt is a whole pixel at 2x.
            let slot = CGRect(x: pill.minX + 9, y: pill.minY + 6.5, width: 15, height: 15)
            let tint = canvas.text.withAlphaComponent(active ? 0.9 : 0.6).cgColor
            bench.draw(tab.brand, rule: rule, in: context, slot: slot, style: .mono, dark: dark, tint: tint,
                       pixelsPerPoint: scale, legacyFill: 0.82)
            canvas.write(tab.title, at: CGPoint(x: slot.maxX + 6, y: pill.midY - 7.5), size: 12, alpha: active ? 0.95 : 0.62)
        }
    }

    /// The mark rendered into `pixels` x `pixels`, as a 1x screen shows it, drawn with each pixel doubled.
    private func drawPixels(_ brand: AgentBrandID, rule: MarkPaddingRule, on canvas: MarkPaddingCanvas, origin: CGPoint,
                            pixels: Int, style: AgentBrandStyle, legacyFill: CGFloat) {
        guard let bitmap = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        bitmap.translateBy(x: 0, y: CGFloat(pixels))
        bitmap.scaleBy(x: 1, y: -1)
        bench.draw(brand, rule: rule, in: bitmap, slot: CGRect(x: 0, y: 0, width: pixels, height: pixels), style: style,
                   dark: dark, tint: canvas.tint, pixelsPerPoint: 1, legacyFill: legacyFill)
        guard let image = bitmap.makeImage() else { return }
        let rect = CGRect(x: origin.x, y: origin.y, width: CGFloat(pixels) * 2, height: CGFloat(pixels) * 2)
        canvas.outline(rect)
        canvas.place(image, in: rect, smooth: false)
    }
}
