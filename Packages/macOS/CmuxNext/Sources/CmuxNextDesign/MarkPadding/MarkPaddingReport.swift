import AppKit
import CmuxAgentBrands

/// The padding gallery's numbers: per rule and mark, how much of the slot the ink covers and spans, and how evenly a
/// rule sizes the marks (the coefficient of variation of each size measure across marks: lower is more consistent).
struct MarkPaddingReport {
    var bench: MarkPaddingBench
    var rules: [MarkPaddingRule] = MarkPaddingRule.allCases

    /// One mark under one rule; every value is a share of the slot's side or area.
    struct Row {
        var name: String
        var wordmark: Bool
        /// Ink area over the slot's area.
        var coverage: CGFloat
        /// The ink's bounding box.
        var width: CGFloat
        var height: CGFloat
        /// The side of the low-pass silhouette (``MarkInk/footprint(_:filter:)``): the referee, no rule's own target
        /// but ``MarkPaddingRule/footprint``'s.
        var footprint: CGFloat
        /// (bbox area x ink area)^(1/4): the catalog rule's own measure of perceived size.
        var blend: CGFloat
        /// The side of a square with the convex hull's area: ``MarkPaddingRule/envelope``'s measure.
        var envelope: CGFloat

        var extent: CGFloat { max(width, height) }
    }

    func rows(_ rule: MarkPaddingRule, brands: [AgentBrandID], slot: CGFloat, style: AgentBrandStyle) -> [Row] {
        // Tabs gave the tight crop 82% of the slot before padding; menus and rows gave it all.
        let legacyFill: CGFloat = style == .mono ? 0.82 : 1
        return brands.compactMap { brand -> Row? in
            guard let spec = AgentBrandCatalog.spec(for: brand),
                  let ink = bench.ink(brand, pointSize: slot, style: style),
                  let placement = bench.placement(brand, rule: rule, slot: slot, style: style, pixelsPerPoint: 2,
                                                  legacyFill: legacyFill)
            else { return nil }
            let box = placement.placed(ink.box)
            let coverage: CGFloat = ink.area * placement.scale * placement.scale
            let hull: CGFloat = ink.hull * placement.scale * placement.scale
            let product: CGFloat = box.width * box.height * coverage
            return Row(name: spec.name, wordmark: spec.isWordmark, coverage: coverage, width: box.width, height: box.height,
                       footprint: ink.footprint(placement), blend: product.squareRoot().squareRoot(), envelope: hull.squareRoot())
        }
    }

    /// The coefficient of variation: the standard deviation over the mean.
    static func spread(_ values: [CGFloat]) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        let count = CGFloat(values.count)
        let mean = values.reduce(0, +) / count
        guard mean > 0 else { return 0 }
        var squares: CGFloat = 0
        for value in values { squares += (value - mean) * (value - mean) }
        return (squares / count).squareRoot() / mean
    }

    private static func percent(_ value: CGFloat) -> String { String(format: "%5.1f%%", Double(value) * 100) }
    private static func share(_ value: CGFloat) -> String { String(format: "%4.2f", Double(value)) }
    private static func pad(_ string: String, _ length: Int) -> String {
        string.padding(toLength: length, withPad: " ", startingAt: 0)
    }

    /// One line per rule: the spread of each size measure over the marks that are not wordmarks, and the extents.
    func summary(brands: [AgentBrandID], slot: CGFloat, style: AgentBrandStyle) -> String {
        let styleName = style == .mono ? "mono (tint)" : "brand"
        var lines: [String] = []
        lines.append("\(Int(slot)) pt slot, \(styleName) style, 2x. Spread = coefficient of variation across marks (wordmarks left out); lower is more consistent.")
        lines.append([Self.pad("rule", 22), "footprint", "  blend", " extent", "    ink", "   hull", "| extent mean", " min", " max", "| footprint mean"].joined(separator: "  "))
        for rule in rules {
            let marks = rows(rule, brands: brands, slot: slot, style: style).filter { !$0.wordmark }
            let extents: [CGFloat] = marks.map(\.extent)
            let footprints: [CGFloat] = marks.map(\.footprint)
            let blends: [CGFloat] = marks.map(\.blend)
            let inks: [CGFloat] = marks.map { $0.coverage.squareRoot() }
            let hulls: [CGFloat] = marks.map(\.envelope)
            let count = CGFloat(max(marks.count, 1))
            let mean: CGFloat = extents.reduce(0, +) / count
            let footprintMean: CGFloat = footprints.reduce(0, +) / count
            let cells: [String] = [
                Self.pad(rule.title, 22), "   " + Self.percent(Self.spread(footprints)), " " + Self.percent(Self.spread(blends)),
                " " + Self.percent(Self.spread(extents)), " " + Self.percent(Self.spread(inks)), " " + Self.percent(Self.spread(hulls)),
                "|        " + Self.share(mean), Self.share(extents.min() ?? 0), Self.share(extents.max() ?? 0),
                "|           " + Self.share(footprintMean),
            ]
            lines.append(cells.joined(separator: "  "))
        }
        return lines.joined(separator: "\n")
    }

    /// One table per rule: each mark's ink coverage of the slot, its ink box and its perceived sizes.
    func tables(brands: [AgentBrandID], slot: CGFloat, style: AgentBrandStyle) -> String {
        let styleName = style == .mono ? "mono" : "brand"
        var lines: [String] = []
        for rule in rules {
            lines.append("")
            lines.append("== \(rule.title) (\(rule.axis)): \(Int(slot)) pt, \(styleName)")
            lines.append([Self.pad("mark", 20), "ink cover", "bbox w x h ", "longer side   ", "footprint", "blend"].joined(separator: "   "))
            for row in rows(rule, brands: brands, slot: slot, style: style) {
                let points = String(format: "%4.1f pt", Double(row.extent * slot))
                let cells: [String] = [
                    Self.pad(row.name, 20), "   " + Self.percent(row.coverage), Self.share(row.width) + " x " + Self.share(row.height),
                    Self.share(row.extent) + "  " + points, "     " + Self.share(row.footprint), " " + Self.share(row.blend),
                ]
                lines.append(cells.joined(separator: "   "))
            }
        }
        return lines.joined(separator: "\n")
    }
}
