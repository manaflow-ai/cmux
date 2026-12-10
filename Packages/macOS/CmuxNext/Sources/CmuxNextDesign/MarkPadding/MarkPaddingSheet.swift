import AppKit
import CmuxAgentBrands

/// The padding gallery's sheets (Lawrence 2026-12-05 on the agent marks in tabs, menus and rows: "problem for a lot
/// of them is not enough padding; think from first principles and make it better"): every mark under every
/// ``MarkPaddingRule``, ``MarkPaddingRule/current`` first, drawn by the app's renderer. ``grid(_:)`` is one row per
/// mark with a faint outline around each slot; ``mocks()`` is one band per rule with a menu, a tab strip and the
/// marks as a 1x screen draws them. Light or dark. Samples to choose from: it ships nothing.
struct MarkPaddingSheet {
    var dark: Bool
    var bench: MarkPaddingBench
    /// The sheet's pixels per point.
    var scale: CGFloat = 2
    var rules: [MarkPaddingRule] = MarkPaddingRule.allCases

    /// The chat harnesses' marks, then the two tools.
    static let harnesses: [AgentBrandID] = [
        .claude, .openai, .gemini, .antigravity, .opencode, .pi, .cursor, .openclaw, .amp, .copilot, .grok, .kiro, .qwen,
        .deepseek, .hermes, .omp, .goose, .aider, .factory, .qoder, .kimi, .codebuddy, .rovodev, .meta,
        .computerUse, .browserUse,
    ]

    /// Every other mark in the catalog (model providers).
    static var providers: [AgentBrandID] { AgentBrandID.allCases.filter { !harnesses.contains($0) } }

    /// One slot of a grid cell: a surface's size and style, and the share of the slot that surface gave the tight
    /// crop before padding (``MarkPaddingRule/current``).
    struct Sample {
        var side: CGFloat
        var style: AgentBrandStyle
        var legacyFill: CGFloat
    }

    /// A menu row (14 pt, brand colors), a tab (15 pt, the tab's tint, 82% before padding), an avatar (32 pt).
    static let samples = [
        Sample(side: 14, style: .brand, legacyFill: 1),
        Sample(side: 15, style: .mono, legacyFill: 0.82),
        Sample(side: 32, style: .brand, legacyFill: 1),
    ]

    static let labelWidth: CGFloat = 128
    static let columnWidth: CGFloat = 132
    static let headerHeight: CGFloat = 60
    static let rowHeight: CGFloat = 44

    /// One row per brand, one column per rule; each cell is the mark in every ``samples`` slot.
    func grid(_ brands: [AgentBrandID]) -> CGImage? {
        let size = CGSize(width: Self.labelWidth + CGFloat(rules.count) * Self.columnWidth + 8,
                          height: Self.headerHeight + CGFloat(brands.count) * Self.rowHeight + 12)
        guard let canvas = MarkPaddingCanvas(size: size, dark: dark, scale: scale) else { return nil }
        canvas.write("Each cell:", at: CGPoint(x: 12, y: 10), size: 9, alpha: 0.5)
        canvas.write("14 pt brand (menu)", at: CGPoint(x: 12, y: 22), size: 9, alpha: 0.5)
        canvas.write("15 pt tint (tab)", at: CGPoint(x: 12, y: 33), size: 9, alpha: 0.5)
        canvas.write("32 pt brand (avatar)", at: CGPoint(x: 12, y: 44), size: 9, alpha: 0.5)
        for (index, rule) in rules.enumerated() {
            let x = Self.labelWidth + CGFloat(index) * Self.columnWidth
            canvas.write(rule.title, at: CGPoint(x: x, y: 12), size: 12, weight: .semibold)
            canvas.write(rule.axis, at: CGPoint(x: x, y: 30), size: 8.5, alpha: 0.55)
        }
        for (line, brand) in brands.enumerated() {
            let top = Self.headerHeight + CGFloat(line) * Self.rowHeight
            let name = AgentBrandCatalog.spec(for: brand)?.name ?? brand.rawValue
            canvas.write(name, at: CGPoint(x: 12, y: top + Self.rowHeight / 2 - 7), alpha: 0.7)
            for (index, rule) in rules.enumerated() {
                var x = Self.labelWidth + CGFloat(index) * Self.columnWidth
                for sample in Self.samples {
                    // Half points are whole pixels at 2x, so every slot sits on the pixel grid.
                    let slot = CGRect(x: x, y: top + (Self.rowHeight - sample.side) / 2, width: sample.side, height: sample.side)
                    canvas.outline(slot)
                    bench.draw(brand, rule: rule, in: canvas.context, slot: slot, style: sample.style, dark: dark,
                               tint: canvas.tint, pixelsPerPoint: scale, legacyFill: sample.legacyFill)
                    x += sample.side + 14
                }
            }
        }
        return canvas.image()
    }
}
