#if DEBUG && os(iOS)
import CmuxHomeCore
import SwiftUI

/// One primitive of a Chief card on the iPhone. The same set the Mac draws: text, rows, options,
/// toggles, slider, progress, table, metrics, timeline, pictures.
struct ChiefWidgetBlockView: View {
    let block: ChiefWidgetBlock

    var body: some View {
        switch block {
        case .text(let text): ChiefWidgetTextView(text: text)
        case .rows(let rows): ChiefWidgetRowsView(rows: rows)
        case .options(let group): ChiefWidgetOptionsView(group: group)
        case .toggles(let toggles): ChiefWidgetTogglesView(toggles: toggles)
        case .slider(let slider): ChiefWidgetSliderView(slider: slider)
        case .progress(let items): ChiefWidgetProgressView(items: items)
        case .table(let table): ChiefWidgetTableView(table: table)
        case .metrics(let metrics): ChiefWidgetMetricsView(metrics: metrics)
        case .timeline(let items): ChiefWidgetTimelineView(items: items)
        case .images(let grid): ChiefWidgetImagesView(grid: grid)
        }
    }
}

/// A quiet well behind segmented tracks, chips, tiles and metrics.
struct ChiefWidgetWell: ViewModifier {
    var radius: CGFloat = 14
    func body(content: Content) -> some View {
        content.background(.primary.opacity(0.06), in: .rect(cornerRadius: radius, style: .continuous))
    }
}

struct ChiefWidgetTextView: View {
    let text: ChiefWidgetText

    var body: some View {
        switch text.style {
        case .body: Text(verbatim: text.text).font(.body)
        case .secondary: Text(verbatim: text.text).font(.subheadline).foregroundStyle(.secondary)
        case .mono:
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(text.text.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    Text(verbatim: String(line)).font(.footnote.monospaced())
                        .foregroundStyle(line.hasPrefix("+") ? .green : line.hasPrefix("-") ? .red : .secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ChiefWidgetWell())
        }
    }
}

struct ChiefWidgetRowsView: View {
    let rows: [ChiefWidgetRow]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().padding(.leading, 26) }
                HStack(spacing: 10) {
                    leading(row).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: row.title).font(.subheadline).lineLimit(1)
                        if let detail = row.detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 4)
                    if let value = row.value { Text(verbatim: value).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
                    if let choice = row.choice {
                        if choice.style == .chips { ChiefWidgetChips(group: choice) } else { ChiefWidgetSegmented(group: choice, compact: true) }
                    }
                }
                .padding(.vertical, 7)
            }
        }
    }

    @ViewBuilder
    private func leading(_ row: ChiefWidgetRow) -> some View {
        if let symbol = row.symbol {
            Image(systemName: symbol).font(.footnote.weight(.semibold))
                .foregroundStyle(row.status.map { ChiefWidgetTint.color($0) } ?? .secondary)
        } else if let status = row.status {
            Circle().fill(ChiefWidgetTint.color(status)).frame(width: 7, height: 7)
        }
    }
}

/// Merge | Hold: a quiet track, the picked segment on a glass lens. Small radius, never a capsule.
struct ChiefWidgetSegmented: View {
    let group: ChiefWidgetOptionGroup
    var compact = false
    @State private var picked: String?

    var body: some View {
        let current = picked ?? group.picked.first
        HStack(spacing: 2) {
            ForEach(group.options, id: \.id) { option in
                let on = option.id == current
                Button { picked = option.id } label: {
                    Text(verbatim: option.label)
                        .font(.footnote.weight(on ? .semibold : .regular))
                        .foregroundStyle(on ? .primary : .secondary)
                        .padding(.horizontal, compact ? 9 : 12)
                        .padding(.vertical, 5)
                        .frame(maxWidth: compact ? nil : .infinity)
                        .background {
                            if on { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 9, style: .continuous)) }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .modifier(ChiefWidgetWell(radius: 11))
    }
}

struct ChiefWidgetChips: View {
    let group: ChiefWidgetOptionGroup

    var body: some View {
        HStack(spacing: 6) {
            ForEach(group.options, id: \.id) { option in
                let on = group.picked.contains(option.id)
                Text(verbatim: option.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(on ? Color.accentColor : .primary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(on ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06), in: .rect(cornerRadius: 7, style: .continuous))
            }
        }
    }
}

struct ChiefWidgetOptionsView: View {
    let group: ChiefWidgetOptionGroup

    var body: some View {
        switch group.style {
        case .segmented: ChiefWidgetSegmented(group: group)
        case .chips: ChiefWidgetChips(group: group)
        case .tiles: tiles
        case .list: list
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(group.options.enumerated()), id: \.element.id) { index, option in
                if index > 0 { Divider().padding(.leading, 30) }
                let on = group.picked.contains(option.id)
                HStack(spacing: 10) {
                    Image(systemName: group.mode == .many ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(verbatim: option.label).font(.subheadline)
                            if option.id == group.recommended { ChiefWidgetDefaultMark() }
                        }
                        if let detail = option.detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 4)
                    if let value = option.value { Text(verbatim: value).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 8)
            }
        }
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(group.options, id: \.id) { option in
                let on = group.picked.contains(option.id)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        if let symbol = option.symbol { Image(systemName: symbol).foregroundStyle(on ? Color.accentColor : Color.secondary) }
                        Text(verbatim: option.label).font(.subheadline.weight(.semibold))
                    }
                    if let value = option.value { Text(verbatim: value).font(.title2.weight(.semibold).monospacedDigit()) }
                    if let detail = option.detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary) }
                    if option.id == group.recommended { ChiefWidgetDefaultMark() }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(ChiefWidgetWell(radius: 16))
                .overlay {
                    if on { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1.5) }
                }
            }
        }
    }
}

struct ChiefWidgetDefaultMark: View {
    var body: some View {
        Text(verbatim: "Default").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(.primary.opacity(0.07), in: .rect(cornerRadius: 4))
    }
}
#endif
