#if DEBUG
import AppKit
import CmuxHomeCore

/// DEBUG ONLY (Chief Widgets Gallery): one view per primitive. Rows, options, toggles, slider and
/// progress here; table, metrics, timeline and pictures in ChiefWidgetBlockViews+Data.swift.
@MainActor
struct ChiefWidgetBlockViews {
    let ink: ChiefWidgetInk

    func make(_ block: ChiefWidgetBlock) -> NSView {
        switch block {
        case .text(let text): self.text(text)
        case .rows(let rows): self.rows(rows)
        case .options(let group): options(group)
        case .toggles(let toggles): self.toggles(toggles)
        case .slider(let slider): self.slider(slider)
        case .progress(let items): progress(items)
        case .table(let table): self.table(table)
        case .metrics(let metrics): self.metrics(metrics)
        case .timeline(let items): timeline(items)
        case .images(let grid): images(grid)
        }
    }

    private func text(_ text: ChiefWidgetText) -> NSView {
        switch text.style {
        case .body: return cwLabel(text.text, ink.body, ink.text, lines: 4)
        case .secondary: return cwLabel(text.text, ink.detail, ink.secondary, lines: 4)
        case .mono:
            let lines: [NSView] = text.text.split(separator: "\n").map { line in
                let color: NSColor = line.hasPrefix("+") ? ink.tone(.success) : line.hasPrefix("-") ? ink.tone(.danger) : ink.secondary
                return cwLabel(String(line), ink.mono, color)
            }
            return cwBox(cwColumn(lines, spacing: 2), fill: ink.well, radius: ChiefWidgetMetrics.innerRadius,
                         padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        }
    }

    /// Rows divided by hairlines, the way a grouped list draws.
    private func rows(_ rows: [ChiefWidgetRow]) -> NSView {
        var views: [NSView] = []
        for (index, row) in rows.enumerated() {
            if index > 0 { views.append(cwHairline(ink)) }
            views.append(self.row(row))
        }
        return cwColumn(views, spacing: 7)
    }

    private func row(_ row: ChiefWidgetRow) -> NSView {
        var leading: [NSView] = []
        if let symbol = row.symbol {
            leading.append(cwSymbol(symbol, row.status.map { ink.tone($0) } ?? ink.secondary, size: 12))
        } else if let status = row.status {
            leading.append(cwDot(ink.tone(status)))
        }
        var words: [NSView] = [cwLabel(row.title, ink.body, ink.text)]
        if let detail = row.detail { words.append(cwLabel(detail, ink.detail, ink.secondary)) }
        var parts = leading + [cwColumn(words, spacing: 1, fill: false), cwSpacer()]
        if let value = row.value { parts.append(cwLabel(value, ink.digits, ink.secondary)) }
        if let choice = row.choice {
            parts.append(choice.style == .chips ? cwChips(choice, ink: ink) : CWSegmented(choice, ink: ink, compact: true))
        }
        return cwRowStack(parts, spacing: 8)
    }

    private func options(_ group: ChiefWidgetOptionGroup) -> NSView {
        switch group.style {
        case .segmented: return CWSegmented(group, ink: ink)
        case .chips: return cwChips(group, ink: ink)
        case .tiles: return tiles(group)
        case .list:
            var views: [NSView] = []
            for (index, option) in group.options.enumerated() {
                if index > 0 { views.append(cwHairline(ink)) }
                let on = group.picked.contains(option.id)
                var words: [NSView] = [cwRowStack([cwLabel(option.label, ink.body, ink.text)] + defaultMark(option, group), spacing: 6)]
                if let detail = option.detail { words.append(cwLabel(detail, ink.detail, ink.secondary)) }
                var parts: [NSView] = [cwCheck(on: on, many: group.mode == .many, ink: ink), cwColumn(words, spacing: 1, fill: false), cwSpacer()]
                if let value = option.value { parts.append(cwLabel(value, ink.digits, ink.secondary)) }
                views.append(cwRowStack(parts, spacing: 9))
            }
            return cwColumn(views, spacing: 7)
        }
    }

    /// Side-by-side choices: the value is the biggest text; the picked tile has the accent ring.
    private func tiles(_ group: ChiefWidgetOptionGroup) -> NSView {
        let tiles: [NSView] = group.options.map { option in
            let on = group.picked.contains(option.id)
            var top: [NSView] = []
            if let symbol = option.symbol { top.append(cwSymbol(symbol, on ? ink.accent : ink.secondary, size: 13)) }
            top.append(cwLabel(option.label, ink.bodyStrong, ink.text))
            top += defaultMark(option, group)
            var lines: [NSView] = [cwRowStack(top, spacing: 5)]
            if let value = option.value { lines.append(cwLabel(value, ink.metric, ink.text)) }
            if let detail = option.detail { lines.append(cwLabel(detail, ink.detail, ink.secondary)) }
            return cwBox(cwColumn(lines, spacing: 4), fill: on ? ink.lens : ink.well, radius: ChiefWidgetMetrics.innerRadius,
                         padding: NSEdgeInsets(top: 10, left: 11, bottom: 10, right: 11), stroke: on ? ink.accent : nil)
        }
        return cwStack(tiles, .horizontal, spacing: 8, alignment: .top, fill: true)
    }

    private func defaultMark(_ option: ChiefWidgetOption, _ group: ChiefWidgetOptionGroup) -> [NSView] {
        guard option.id == group.recommended else { return [] }
        return [cwBox(cwLabel("Default", ink.caption, ink.secondary), fill: ink.well, radius: 4,
                      padding: NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5))]
    }

    private func toggles(_ toggles: [ChiefWidgetToggle]) -> NSView {
        var views: [NSView] = []
        for (index, toggle) in toggles.enumerated() {
            if index > 0 { views.append(cwHairline(ink)) }
            let control = NSSwitch()
            control.state = toggle.on ? .on : .off
            control.controlSize = .small
            control.translatesAutoresizingMaskIntoConstraints = false
            var parts: [NSView] = [cwLabel(toggle.label, ink.body, ink.text), cwSpacer()]
            if let detail = toggle.detail {
                parts.append(cwBox(cwLabel(detail, ink.caption, ink.secondary), fill: ink.well, radius: 4,
                                   padding: NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5)))
            }
            parts.append(control)
            views.append(cwRowStack(parts, spacing: 8))
        }
        return cwColumn(views, spacing: 7)
    }

    private func slider(_ slider: ChiefWidgetSlider) -> NSView {
        let control = NSSlider(value: slider.value, minValue: slider.min, maxValue: slider.max, target: nil, action: nil)
        control.controlSize = .small
        control.translatesAutoresizingMaskIntoConstraints = false
        let top = cwRowStack([cwLabel(slider.label, ink.body, ink.secondary), cwSpacer(), cwLabel(slider.valueText, ink.metric, ink.text)])
        var lines: [NSView] = [top, control]
        if slider.minLabel != nil || slider.maxLabel != nil {
            lines.append(cwRowStack([cwLabel(slider.minLabel ?? "", ink.caption, ink.tertiary), cwSpacer(),
                                     cwLabel(slider.maxLabel ?? "", ink.caption, ink.tertiary)]))
        }
        return cwColumn(lines, spacing: 4)
    }

    private func progress(_ items: [ChiefWidgetProgress]) -> NSView {
        let views: [NSView] = items.map { item in
            let percent = item.fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "Queued"
            var top: [NSView] = [cwLabel(item.label, ink.body, ink.text), cwSpacer()]
            if let detail = item.detail {
                top.append(cwLabel(detail, ink.detail, item.tone == .neutral ? ink.secondary : ink.tone(item.tone)))
            }
            top.append(cwLabel(percent, ink.digits, ink.text))
            let fill = item.tone == .neutral ? ink.text.withAlphaComponent(0.75) : ink.tone(item.tone)
            return cwColumn([cwRowStack(top, spacing: 8), CWBar(fraction: item.fraction, fill: fill, track: ink.well)], spacing: 5)
        }
        return cwColumn(views, spacing: 11)
    }
}
#endif
