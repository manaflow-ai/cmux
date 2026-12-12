#if DEBUG && os(iOS)
import CmuxHomeCore
import SwiftUI

/// The primitives that set a value or show data: toggles, slider, progress, table, metrics, timeline
/// and pictures.
struct ChiefWidgetTogglesView: View {
    let toggles: [ChiefWidgetToggle]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(toggles.enumerated()), id: \.element.id) { index, toggle in
                if index > 0 { Divider() }
                Toggle(isOn: .constant(toggle.on)) {
                    HStack(spacing: 6) {
                        Text(verbatim: toggle.label).font(.subheadline)
                        if let detail = toggle.detail {
                            Text(verbatim: detail).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.primary.opacity(0.07), in: .rect(cornerRadius: 4))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}

struct ChiefWidgetSliderView: View {
    let slider: ChiefWidgetSlider
    @State private var value: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: slider.label).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: slider.valueText).font(.title3.weight(.semibold).monospacedDigit())
            }
            Slider(value: Binding(get: { value ?? slider.value }, set: { value = $0 }), in: slider.min...slider.max, step: slider.step)
            HStack {
                Text(verbatim: slider.minLabel ?? "")
                Spacer()
                Text(verbatim: slider.maxLabel ?? "")
            }
            .font(.caption).foregroundStyle(.tertiary)
        }
    }
}

struct ChiefWidgetProgressView: View {
    let items: [ChiefWidgetProgress]

    var body: some View {
        VStack(spacing: 12) {
            ForEach(items, id: \.id) { item in
                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        Text(verbatim: item.label).font(.subheadline).lineLimit(1)
                        Spacer(minLength: 4)
                        if let detail = item.detail {
                            Text(verbatim: detail).font(.footnote)
                                .foregroundStyle(item.tone == .neutral ? Color.secondary : ChiefWidgetTint.color(item.tone)).lineLimit(1)
                        }
                        Text(verbatim: item.fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "Queued")
                            .font(.footnote.monospacedDigit().weight(.medium))
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.primary.opacity(0.08))
                            Capsule().fill(item.tone == .neutral ? Color.primary.opacity(0.75) : ChiefWidgetTint.color(item.tone))
                                .frame(width: max(5, proxy.size.width * (item.fraction ?? 0.18)))
                                .opacity(item.fraction == nil ? 0.45 : 1)
                        }
                    }
                    .frame(height: 5)
                }
            }
        }
    }
}

struct ChiefWidgetTableView: View {
    let table: ChiefWidgetTable

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                ForEach(Array(table.columns.enumerated()), id: \.offset) { index, column in
                    Text(verbatim: column).font(.caption.weight(.medium)).foregroundStyle(.tertiary)
                        .gridColumnAlignment(table.numeric.contains(index) ? .trailing : .leading)
                }
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                        Text(verbatim: cell)
                            .font(table.numeric.contains(index) ? .subheadline.monospacedDigit() : .subheadline)
                            .foregroundStyle(index == 0 ? .primary : .secondary)
                    }
                }
            }
        }
    }
}

struct ChiefWidgetMetricsView: View {
    let metrics: [ChiefWidgetMetric]

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(metrics, id: \.id) { metric in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: metric.label).font(.caption).foregroundStyle(.tertiary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(verbatim: metric.value).font(.title3.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                        if let delta = metric.delta {
                            Text(verbatim: delta).font(.caption.weight(.semibold)).foregroundStyle(metric.deltaGood ? .green : .red)
                        }
                    }
                    if metric.spark.count > 1 {
                        ChiefWidgetSpark(values: metric.spark).stroke(metric.delta == nil ? Color.secondary : (metric.deltaGood ? .green : .red),
                                                                      style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(height: 16)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(ChiefWidgetWell())
            }
        }
    }
}

struct ChiefWidgetSpark: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        guard values.count > 1, let low = values.min(), let high = values.max() else { return Path() }
        let span = max(high - low, 0.0001)
        var path = Path()
        for (index, value) in values.enumerated() {
            let point = CGPoint(x: rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1),
                                y: rect.maxY - rect.height * CGFloat((value - low) / span))
            index == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        return path
    }
}

struct ChiefWidgetTimelineView: View {
    let items: [ChiefWidgetTimelineItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items, id: \.id) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: item.time).font(.footnote.monospacedDigit())
                        .foregroundStyle(item.state == .now ? .primary : .tertiary)
                        .frame(width: 70, alignment: .leading)
                    dot(item.state)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.title).font(.subheadline.weight(item.state == .now ? .semibold : .regular))
                            .foregroundStyle(item.state == .done ? .secondary : .primary)
                        if let detail = item.detail {
                            Text(verbatim: detail).font(.footnote).foregroundStyle(item.state == .failed ? .red : .secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func dot(_ state: ChiefWidgetTimelineItem.State) -> some View {
        switch state {
        case .next: Circle().strokeBorder(.tertiary, lineWidth: 1).frame(width: 9, height: 9)
        case .now: Circle().fill(Color.accentColor).frame(width: 9, height: 9)
        case .done: Circle().fill(.tertiary).frame(width: 9, height: 9)
        case .failed: Circle().fill(.red).frame(width: 9, height: 9)
        }
    }
}

struct ChiefWidgetImagesView: View {
    let grid: ChiefWidgetImageGrid

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !grid.headers.isEmpty {
                HStack(spacing: 8) {
                    ForEach(grid.headers, id: \.self) { Text(verbatim: $0).font(.caption.weight(.medium)).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: max(grid.columns, 1)), spacing: 8) {
                ForEach(grid.items, id: \.id) { item in
                    let picked = grid.pick?.picked.contains(item.id) == true
                    VStack(spacing: 4) {
                        ChiefWidgetSketch(item: item)
                            .aspectRatio(grid.columns == 1 ? 16 / 9 : grid.columns > 2 ? 1 : 3 / 2, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(picked ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: picked ? 2 : 1)
                            }
                        if grid.headers.isEmpty || grid.pick != nil {
                            Text(verbatim: item.caption).font(.caption).foregroundStyle(picked ? .primary : .secondary)
                        }
                    }
                }
            }
        }
    }
}

/// A fixture picture: a sketch of an app window, so the gallery needs no image files.
struct ChiefWidgetSketch: View {
    let item: ChiefWidgetImageGrid.Item

    var body: some View {
        let dark = item.look == .dark
        GeometryReader { proxy in
            let side = proxy.size.width * 0.26
            ZStack(alignment: .topLeading) {
                (dark ? Color(white: 0.13) : Color(white: 0.98))
                (dark ? Color(white: 0.18) : Color(white: 0.93)).frame(width: side)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(0..<4, id: \.self) { line in
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 2).fill(dark ? .white.opacity(0.22) : .black.opacity(0.12)).frame(width: side - 12, height: 4)
                            RoundedRectangle(cornerRadius: 2).fill(dark ? .white.opacity(0.22) : .black.opacity(0.12))
                                .frame(width: (proxy.size.width - side - 16) * (line % 2 == 0 ? 0.9 : 0.6), height: 4)
                        }
                    }
                    Spacer()
                    RoundedRectangle(cornerRadius: 3).fill(Color(hue: item.hue, saturation: 0.55, brightness: 0.9))
                        .frame(width: (proxy.size.width - side) * 0.4, height: 9).padding(.leading, side + 2)
                }
                .padding(6)
                if let duration = item.duration {
                    Color.black.opacity(0.35)
                    Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(verbatim: duration).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(8)
                }
            }
        }
    }
}
#endif
