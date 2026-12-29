import AppKit
import CmuxNextDesign

/// `VStack`, `LazyVStack`, `Group`, `ForEach`, `Reorderable` (vertical) and `HStack` (horizontal).
/// Vertical: each child fills the width, or keeps its natural width at the stack's `alignment`; the
/// height is the sum plus `spacing`. Horizontal: children keep their natural widths, filling children
/// share what is left (spacers last), text shrinks when the row is too narrow (lowest `layoutPriority` first,
/// never a `fixedSize` text), and each child sits at the row's `alignment` (`top`, `bottom`; centered by default)
/// on the row's height, or with `firstTextBaseline` / `lastTextBaseline` on one shared text baseline (a child
/// with no text aligns its bottom there, as in SwiftUI: AM/PM beside a big time). A section is a short list (budget 4096 nodes), so every child is laid out:
/// `LazyVStack` draws as a `VStack`.
class AppSceneStackNSView: AppSceneNodeNSView {
    private var isHorizontal: Bool { node.type == .hStack }
    private var spacing: CGFloat { node.number("spacing").map { CGFloat($0) } ?? (isHorizontal ? Metrics.space2 : 0) }

    override var contentNaturalWidth: CGFloat? {
        guard isHorizontal else { return nil }
        var total = spacing * CGFloat(max(0, childViews.count - 1))
        for child in childViews {
            guard !child.isSpacer, let width = child.naturalWidth else { return nil }
            total += width
        }
        return total
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        guard !childViews.isEmpty else { return 0 }
        if isHorizontal {
            let childWidths = widths(for: width)
            if let placed = baselinePlacement(childWidths) { return placed.height }
            var maxHeight: CGFloat = 0
            for index in 0..<childViews.count {
                let h = childViews[index].height(width: childWidths[index])
                if h > maxHeight { maxHeight = h }
            }
            return maxHeight
        }
        var total: CGFloat = 0
        for child in childViews { total += child.height(width: width) }
        return total + spacing * CGFloat(childViews.count - 1)
    }

    override func layoutContent(in rect: CGRect) {
        let count = childViews.count
        guard count > 0 else { return }
        let spacing = self.spacing
        let alignment = node.string("alignment")
        if isHorizontal {
            var x = rect.minX
            let childWidths = widths(for: rect.width)
            let placed = baselinePlacement(childWidths)
            for index in 0..<count {
                let child = childViews[index]
                let width = childWidths[index]
                let height = placed?.heights[index] ?? child.height(width: width)
                // `alignment` top, center (the default), bottom or a text baseline, as SwiftUI's HStack (the view is flipped).
                let y: CGFloat = if let placed { rect.minY + placed.tops[index] } else {
                    switch alignment {
                    case "top": rect.minY
                    case "bottom": rect.maxY - height
                    default: rect.minY + (rect.height - height) / 2
                    }
                }
                let frame = CGRect(x: x, y: y, width: width, height: height).integral
                if child.frame != frame { child.frame = frame }
                x += width + spacing
            }
            return
        }
        var y = rect.minY
        // In a widget tile a stack taller than its content (its frame filling the tile) gives the room
        // left to its spacers, as SwiftUI does: a widget's Spacer pushes its big number to the bottom.
        // Elsewhere a vertical stack lays its children from the top, as before widgets.
        var spacers = 0
        for child in childViews where child.isSpacer { spacers += 1 }
        if spacers > 0 && drawsInWidgetTile {
            var measuredWidths = [CGFloat](repeating: rect.width, count: count)
            var measuredHeights = [CGFloat](repeating: 0, count: count)
            var fullWidthHeights = [CGFloat](repeating: 0, count: count)
            var totalHeight = spacing * CGFloat(count - 1)
            for index in 0..<count {
                let child = childViews[index]
                let width = min(child.naturalWidth ?? rect.width, rect.width)
                let height = child.height(width: width)
                let fullHeight = width == rect.width ? height : child.height(width: rect.width)
                measuredWidths[index] = width
                measuredHeights[index] = height
                fullWidthHeights[index] = fullHeight
                totalHeight += fullHeight
            }
            let slack = max(0, rect.height - totalHeight) / CGFloat(spacers)
            for index in 0..<count {
                let child = childViews[index]
                if child.isSpacer, slack > 0 {
                    let height = fullWidthHeights[index] + slack
                    let frame = CGRect(x: rect.minX, y: y, width: rect.width, height: height)
                    if child.frame != frame { child.frame = frame }
                    y += height + spacing
                    continue
                }
                let width = measuredWidths[index]
                let x: CGFloat = switch alignment {
                case "center": rect.minX + (rect.width - width) / 2
                case "trailing": rect.maxX - width
                default: rect.minX
                }
                let height = measuredHeights[index]
                let frame = CGRect(x: x, y: y, width: width, height: height)
                if child.frame != frame { child.frame = frame }
                y += height + spacing
            }
            return
        }
        for child in childViews {
            let width = min(child.naturalWidth ?? rect.width, rect.width)
            let x: CGFloat = switch alignment {
            case "center": rect.minX + (rect.width - width) / 2
            case "trailing": rect.maxX - width
            default: rect.minX
            }
            let height = child.height(width: width)
            let frame = CGRect(x: x, y: y, width: width, height: height)
            if child.frame != frame { child.frame = frame }
            y += height + spacing
        }
    }

    /// With `firstTextBaseline` or `lastTextBaseline`: each child's top below the row's top, so every
    /// child's baseline (its bottom when it has no text) is on one line, and the row's height.
    private func baselinePlacement(_ widths: [CGFloat]) -> (tops: [CGFloat], heights: [CGFloat], height: CGFloat)? {
        let last: Bool
        switch node.string("alignment") {
        case "firstTextBaseline": last = false
        case "lastTextBaseline": last = true
        default: return nil
        }
        let count = childViews.count
        var heights = [CGFloat](repeating: 0, count: count)
        var baselines = [CGFloat](repeating: 0, count: count)
        var line: CGFloat = 0
        for index in 0..<count {
            let child = childViews[index]
            let width = widths[index]
            let height = child.height(width: width)
            let baseline = last
                ? height - (child.lastBaselineFromBottom(width: width) ?? 0)
                : child.firstBaseline(width: width) ?? height
            heights[index] = height
            baselines[index] = baseline
            if index == 0 || baseline > line { line = baseline }
        }
        var tops = [CGFloat](repeating: 0, count: count)
        var maxHeight: CGFloat = 0
        for index in 0..<count {
            let top = line - baselines[index]
            tops[index] = top
            let bottom = top + heights[index]
            if index == 0 || bottom > maxHeight { maxHeight = bottom }
        }
        return (tops, heights, maxHeight)
    }

    override func firstBaseline(width: CGFloat) -> CGFloat? {
        let p = padding
        let inner = max(0, width - p.left - p.right)
        if isHorizontal {
            guard node.string("alignment") == "firstTextBaseline" else { return nil }
            let childWidths = widths(for: inner)
            guard let placed = baselinePlacement(childWidths) else { return nil }
            for index in 0..<childViews.count {
                if let baseline = childViews[index].firstBaseline(width: childWidths[index]) {
                    return p.top + placed.tops[index] + baseline
                }
            }
            return nil
        }
        guard let first = childViews.first else { return nil }
        return first.firstBaseline(width: min(first.naturalWidth ?? inner, inner)).map { $0 + p.top }
    }

    override func lastBaselineFromBottom(width: CGFloat) -> CGFloat? {
        guard !isHorizontal, let last = childViews.last else { return nil }
        let p = padding
        let inner = max(0, width - p.left - p.right)
        return last.lastBaselineFromBottom(width: min(last.naturalWidth ?? inner, inner)).map { $0 + p.bottom }
    }

    /// The horizontal stack's child widths in `width`.
    private func widths(for width: CGFloat) -> [CGFloat] {
        let count = childViews.count
        guard count > 0 else { return [] }
        var out = [CGFloat](repeating: 0, count: count)
        var fixed: CGFloat = 0
        var fillers: [Int] = []
        var spacers: [Int] = []
        for index in 0..<count {
            let child = childViews[index]
            if child.isSpacer {
                spacers.append(index)
            } else if let natural = child.naturalWidth {
                out[index] = natural
                fixed += natural
            } else {
                fillers.append(index)
            }
        }
        var left = width - fixed - spacing * CGFloat(max(0, count - 1))
        if left >= 0 {
            let takers = fillers.isEmpty ? spacers : fillers
            if !takers.isEmpty {
                let share = left / CGFloat(takers.count)
                for index in takers { out[index] = share }
            }
            return out
        }
        // Too narrow: text gives up width, never below zero: the lowest `layoutPriority` first, then from the last one
        // back; a text with `fixedSize` "horizontal" (or "both") keeps its width.
        var givers: [(offset: Int, index: Int, priority: Double)] = []
        for (offset, index) in (0..<count).reversed().enumerated() {
            let child = childViews[index]
            if child is AppSceneTextNSView && !Self.keepsWidth(child.node) {
                givers.append((offset, index, child.node.number("layoutPriority") ?? 0))
            }
        }
        givers.sort { a, b in a.priority != b.priority ? a.priority < b.priority : a.offset < b.offset }
        for giver in givers where left < 0 {
            let give = min(out[giver.index], -left)
            out[giver.index] -= give
            left += give
        }
        return out
    }

    /// Whether a text keeps its natural width in a row that is too narrow (`fixedSize` "horizontal" or "both").
    private static func keepsWidth(_ node: AppSceneNode) -> Bool {
        switch node.string("fixedSize") {
        case "horizontal", "both": true
        default: false
        }
    }
}
