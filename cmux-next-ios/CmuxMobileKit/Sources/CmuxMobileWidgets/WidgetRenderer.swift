#if canImport(SwiftUI)
import SwiftUI

/// How a rendered control acts. In the widget extension a button becomes an App Intent
/// (`Button(intent:)`); in the app's preview it runs the script's `onAction` in place.
public struct WidgetInteraction: Sendable {
    public var control: @MainActor @Sendable (_ action: String, _ value: String?, _ label: AnyView) -> AnyView
    public var link: @MainActor @Sendable (_ url: URL, _ label: AnyView) -> AnyView

    public init(
        control: @escaping @MainActor @Sendable (_ action: String, _ value: String?, _ label: AnyView) -> AnyView,
        link: @escaping @MainActor @Sendable (_ url: URL, _ label: AnyView) -> AnyView = { url, label in AnyView(Link(destination: url) { label }) }
    ) {
        self.control = control
        self.link = link
    }

    public static let inert = WidgetInteraction(control: { _, _, label in label }, link: { _, label in label })
}

extension EnvironmentValues {
    @Entry public var widgetInteraction: WidgetInteraction = .inert
    @Entry public var agentWidgetFamily: AgentWidgetFamily = .medium
}

/// Draws a widget tree: the root's background and padding, then each node by type.
public struct AgentWidgetView: View {
    let tree: WidgetNode
    let family: AgentWidgetFamily

    public init(tree: WidgetNode, family: AgentWidgetFamily) {
        self.tree = tree
        self.family = family
    }

    public var body: some View {
        WidgetNodeView(node: tree.type == "root" ? WidgetNode(type: "vstack", props: tree.props.filter { ["spacing", "align"].contains($0.key) }, children: tree.children) : tree)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: WidgetStyle.frameAlignment(tree.string("align") ?? "topLeading"))
            .environment(\.agentWidgetFamily, family)
            .tint(tree.string("tint").flatMap(WidgetStyle.color) ?? .accentColor)
            .modifier(SchemeOverride(scheme: tree.string("scheme")))
    }

    /// The root's background, for `containerBackground(for: .widget)` in the extension
    /// and the card behind the app's preview.
    public static func background(for tree: WidgetNode) -> some View {
        WidgetStyle.background(tree.props["background"])
    }

    public static func url(for tree: WidgetNode) -> URL? {
        tree.string("url").flatMap(WidgetStyle.safeURL)
    }
}

/// `ui.root({scheme: "dark"})`: a widget with its own fixed dark (or light) background draws its
/// system colors (primary, secondary, separators) for that background, not for the phone's mode.
struct SchemeOverride: ViewModifier {
    let scheme: String?

    func body(content: Content) -> some View {
        switch scheme {
        case "dark": content.environment(\.colorScheme, .dark)
        case "light": content.environment(\.colorScheme, .light)
        default: content
        }
    }
}

struct WidgetNodeView: View {
    let node: WidgetNode
    @Environment(\.widgetInteraction) private var interaction
    @Environment(\.agentWidgetFamily) private var family

    var body: some View {
        content
            .modifier(CommonModifiers(node: node))
    }

    @ViewBuilder private var content: some View {
        switch WidgetComponent(rawValue: node.type) {
        case .vstack, .root:
            VStack(alignment: WidgetStyle.horizontal(node.string("align")), spacing: node.number("spacing").map { CGFloat($0) } ?? 4) { children }
        case .hstack:
            HStack(alignment: WidgetStyle.vertical(node.string("align")), spacing: node.number("spacing").map { CGFloat($0) } ?? 6) { children }
        case .zstack:
            ZStack(alignment: WidgetStyle.frameAlignment(node.string("align") ?? "center")) { children }
        case .frame:
            VStack(spacing: 0) { children }
        case .spacer:
            Spacer(minLength: node.number("min").map { CGFloat($0) } ?? 0)
        case .divider:
            Rectangle().fill(.separator).frame(height: 1 / 3)
        case .text:
            WidgetText(node: node)
        case .symbol:
            Image(systemName: WidgetStyle.symbolName(node.string("name")))
                .font(.system(size: node.number("size").map { CGFloat($0) } ?? 15, weight: WidgetStyle.weight(node.string("weight")) ?? .semibold))
                .foregroundStyle(WidgetStyle.foreground(node.string("color")))
                .symbolRenderingMode(node.bool("multicolor") == true ? .multicolor : .hierarchical)
        case .stat:
            WidgetStat(node: node)
        case .gauge:
            WidgetGauge(node: node)
        case .progress:
            WidgetProgress(node: node)
        case .badge:
            WidgetBadge(node: node)
        case .dot:
            Circle().fill(WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor)
                .frame(width: node.number("size").map { CGFloat($0) } ?? 7, height: node.number("size").map { CGFloat($0) } ?? 7)
        case .row:
            WidgetRow(node: node)
        case .sparkline:
            WidgetSparkline(node: node)
        case .bars:
            WidgetBars(node: node)
        case .digits:
            WidgetDigits(node: node)
        case .timer:
            WidgetTimer(node: node)
        case .empty:
            WidgetEmpty(node: node)
        case .button, .toggle:
            WidgetControl(node: node)
        case .link:
            if let url = node.string("url").flatMap(WidgetStyle.safeURL) {
                interaction.link(url, AnyView(VStack(alignment: .leading, spacing: 0) { children }))
            } else {
                VStack(alignment: .leading, spacing: 0) { children }
            }
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private var children: some View {
        // visible-only: a widget's children, at most WidgetLimits.maxNodes in all, drawn in one fixed-size widget.
        ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
            WidgetNodeView(node: child)
        }
    }
}

/// Props every component takes: padding, frame, background, corner radius, opacity.
struct CommonModifiers: ViewModifier {
    let node: WidgetNode

    func body(content: Content) -> some View {
        let padding = node.number("padding").map { CGFloat($0) }
        let radius = CGFloat(node.number("cornerRadius") ?? (node.props["background"] != nil && node.type != "root" ? 10 : 0))
        content
            .padding(padding ?? 0)
            .frame(
                minWidth: nil,
                maxWidth: node.bool("fill") == true || node.string("maxWidth") == "infinity" ? .infinity : nil,
                maxHeight: node.bool("fillHeight") == true ? .infinity : nil,
                alignment: WidgetStyle.frameAlignment(node.string("align") ?? "leading")
            )
            .frame(width: node.number("width").map { CGFloat($0) }, height: node.number("height").map { CGFloat($0) })
            .background {
                if node.type != "root", let background = node.props["background"] {
                    WidgetStyle.background(background)
                        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                }
            }
            .opacity(node.number("opacity") ?? 1)
            // Text first by default: a Text that may shrink (minimumScaleFactor) is as flexible as a
            // Spacer beside it, so without this a stack splits the room and the label truncates.
            .layoutPriority(node.number("priority") ?? (node.type == "text" ? 1 : 0))
    }
}

struct WidgetText: View {
    let node: WidgetNode

    var body: some View {
        Text(node.string("value") ?? "")
            .font(WidgetStyle.font(node))
            .foregroundStyle(WidgetStyle.foreground(node.string("color")))
            .lineLimit(node.number("lines").map { Int($0) } ?? 1)
            .multilineTextAlignment(WidgetStyle.textAlignment(node.string("textAlign")))
            .minimumScaleFactor(node.number("minScale") ?? 0.75)
            .monospacedDigit()
            .contentTransition(.numericText())
    }
}

struct WidgetStat: View {
    let node: WidgetNode

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                if let symbol = node.string("symbol") {
                    Image(systemName: WidgetStyle.symbolName(symbol)).font(.caption2.weight(.semibold))
                }
                Text(node.string("label") ?? "").font(.caption2.weight(.semibold)).textCase(.uppercase)
            }
            .foregroundStyle(WidgetStyle.foreground(node.string("labelColor") ?? "secondary"))
            .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(node.string("value") ?? "–")
                    .font(.system(size: node.number("size").map { CGFloat($0) } ?? 28, weight: .bold, design: .rounded))
                    .foregroundStyle(WidgetStyle.foreground(node.string("color")))
                    .contentTransition(.numericText())
                if let unit = node.string("unit") {
                    Text(unit).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            if let caption = node.string("caption") {
                Text(caption).font(.caption2).foregroundStyle(WidgetStyle.foreground(node.string("captionColor") ?? "secondary")).lineLimit(1)
            }
        }
        .monospacedDigit()
    }
}

struct WidgetGauge: View {
    let node: WidgetNode
    @Environment(\.agentWidgetFamily) private var family

    var body: some View {
        let value = min(1, max(0, node.number("value") ?? 0))
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        if family == .circular {
            Gauge(value: value) {
                Text(node.string("label") ?? "")
            } currentValueLabel: {
                Text(node.string("center") ?? "\(Int(value * 100))")
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(color)
        } else {
            let size = CGFloat(node.number("size") ?? 56)
            let line = max(4, size / 9)
            ZStack {
                Circle().stroke(color.opacity(0.18), lineWidth: line)
                Circle().trim(from: 0, to: value)
                    .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text(node.string("center") ?? "\(Int(value * 100))%")
                        .font(.system(size: size * 0.3, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.5)
                    if let label = node.string("label") {
                        Text(label).font(.system(size: max(8, size * 0.14), weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .padding(line)
            }
            .frame(width: size, height: size)
        }
    }
}

struct WidgetProgress: View {
    let node: WidgetNode

    var body: some View {
        let value = min(1, max(0, node.number("value") ?? 0))
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        VStack(alignment: .leading, spacing: 3) {
            if let label = node.string("label") {
                HStack {
                    Text(label).font(.caption2.weight(.semibold))
                    Spacer(minLength: 4)
                    Text(node.string("trailing") ?? "\(Int(value * 100))%").font(.caption2).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(color.opacity(0.18))
                    Capsule().fill(color).frame(width: max(proxy.size.width * value, value > 0 ? 4 : 0))
                }
            }
            .frame(height: CGFloat(node.number("thickness") ?? 6))
        }
    }
}

struct WidgetBadge: View {
    let node: WidgetNode

    var body: some View {
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        HStack(spacing: 3) {
            if let symbol = node.string("symbol") {
                Image(systemName: WidgetStyle.symbolName(symbol))
            }
            Text(node.string("text") ?? "")
        }
        .font(.system(size: CGFloat(node.number("size") ?? 10), weight: .bold))
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .foregroundStyle(node.bool("filled") == true ? AnyShapeStyle(.white) : AnyShapeStyle(color))
        .background(Capsule().fill(node.bool("filled") == true ? color : color.opacity(0.16)))
        .fixedSize() // A status word is never cut: the text beside it gives way instead.
    }
}

struct WidgetRow: View {
    let node: WidgetNode
    @Environment(\.agentWidgetFamily) private var family

    var body: some View {
        HStack(spacing: 8) {
            if let status = node.string("status") {
                StatusMark(status: status)
            } else if let symbol = node.string("symbol") {
                Image(systemName: WidgetStyle.symbolName(symbol))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WidgetStyle.foreground(node.string("symbolColor") ?? "accent"))
                    .frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(node.string("title") ?? "")
                    .font(.system(size: family == .large ? 14 : 13, weight: .semibold))
                    .lineLimit(1)
                if let subtitle = node.string("subtitle"), !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(node.number("subtitleLines").map { Int($0) } ?? 1)
                }
            }
            Spacer(minLength: 4)
            if let badge = node.string("badge") {
                WidgetBadge(node: WidgetNode(type: "badge", props: ["text": .string(badge), "color": node.props["badgeColor"] ?? .string(WidgetStyle.statusColorName(node.string("status"))) ]))
            } else if let trailing = node.string("trailing") {
                Text(trailing).font(.caption2.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The status dot a row shows: running pulses green, waiting is orange, and so on.
struct StatusMark: View {
    let status: String

    var body: some View {
        let color = WidgetStyle.color(WidgetStyle.statusColorName(status)) ?? .secondary
        ZStack {
            if status == "running" || status == "waiting" {
                Circle().fill(color.opacity(0.25)).frame(width: 14, height: 14)
            }
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
    }
}

struct WidgetSparkline: View {
    let node: WidgetNode

    var body: some View {
        let values = Array((node.props["values"]?.array ?? []).compactMap(\.number).prefix(64))
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        GeometryReader { proxy in
            let points = Self.points(values, in: proxy.size)
            ZStack {
                if node.bool("fillArea") != false, points.count > 1 {
                    Path { path in
                        path.move(to: CGPoint(x: points[0].x, y: proxy.size.height))
                        points.forEach { path.addLine(to: $0) }
                        path.addLine(to: CGPoint(x: points[points.count - 1].x, y: proxy.size.height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.3), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                }
                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: first)
                    points.dropFirst().forEach { path.addLine(to: $0) }
                }
                .stroke(color, style: StrokeStyle(lineWidth: CGFloat(node.number("lineWidth") ?? 2), lineCap: .round, lineJoin: .round))
            }
        }
        .frame(height: CGFloat(node.number("height") ?? 32))
    }

    static func points(_ values: [Double], in size: CGSize) -> [CGPoint] {
        guard values.count > 1, let low = values.min(), let high = values.max() else { return [] }
        let span = max(high - low, 0.0001)
        return values.enumerated().map { index, value in
            CGPoint(
                x: size.width * CGFloat(index) / CGFloat(values.count - 1),
                y: size.height - size.height * CGFloat((value - low) / span) * 0.9 - 1
            )
        }
    }
}

struct WidgetBars: View {
    let node: WidgetNode

    var body: some View {
        let values = Array((node.props["values"]?.array ?? []).compactMap(\.number).prefix(64))
        let high = max(values.max() ?? 1, 0.0001)
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        let labels = (node.props["labels"]?.array ?? []).compactMap(\.string)
        VStack(spacing: 2) {
            HStack(alignment: .bottom, spacing: CGFloat(node.number("gap") ?? 3)) {
                // visible-only: a chart's bars inside one widget, at most 64.
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(index == values.count - 1 ? color : color.opacity(0.45))
                        .frame(height: max(2, CGFloat(value / high) * CGFloat(node.number("height") ?? 36)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: CGFloat(node.number("height") ?? 36), alignment: .bottom)
            if !labels.isEmpty {
                HStack(spacing: CGFloat(node.number("gap") ?? 3)) {
                    // visible-only: the chart's labels, one per bar.
                    ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                        Text(label).font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

/// Retro scoreboard digits: a dark panel with glowing seven-segment-style numerals.
struct WidgetDigits: View {
    let node: WidgetNode

    var body: some View {
        let color = WidgetStyle.color(node.string("color") ?? "orange") ?? .orange
        let size = CGFloat(node.number("size") ?? 40)
        let value = node.string("value") ?? "0"
        let width = Int(node.number("pad") ?? 0)
        let padded = width > value.count ? String(repeating: "0", count: width - value.count) + value : value
        Text(padded)
            .font(.system(size: size, weight: .heavy, design: .monospaced))
            .kerning(size * 0.06)
            .foregroundStyle(color)
            .shadow(color: color.opacity(0.7), radius: size * 0.12)
            .padding(.horizontal, size * 0.18)
            .padding(.vertical, size * 0.06)
            .background(
                RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                    .fill(Color.black.opacity(0.85))
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                            .strokeBorder(color.opacity(0.35), lineWidth: 1)
                    )
            )
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .contentTransition(.numericText())
    }
}

struct WidgetTimer: View {
    let node: WidgetNode

    var body: some View {
        let since = Date(timeIntervalSince1970: (node.number("since") ?? 0) / 1000)
        Group {
            if node.string("style") == "timer" {
                Text(since, style: .timer)
            } else {
                Text(since, style: .relative)
            }
        }
        .font(WidgetStyle.font(node))
        .foregroundStyle(WidgetStyle.foreground(node.string("color") ?? "secondary"))
        .monospacedDigit()
        .lineLimit(1)
    }
}

struct WidgetEmpty: View {
    let node: WidgetNode
    @Environment(\.agentWidgetFamily) private var family

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: WidgetStyle.symbolName(node.string("symbol") ?? "tray"))
                .font(.system(size: family == .small ? 22 : 26, weight: .semibold))
                .foregroundStyle(WidgetStyle.foreground(node.string("color") ?? "secondary"))
            Text(node.string("title") ?? "")
                .font(.system(size: 13, weight: .semibold))
                .multilineTextAlignment(.center)
            if let message = node.string("message"), family != .circular {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WidgetControl: View {
    let node: WidgetNode
    @Environment(\.widgetInteraction) private var interaction

    var body: some View {
        let action = node.string("action") ?? ""
        let value = node.string("value") ?? (node.type == "toggle" ? String(!(node.bool("isOn") ?? false)) : nil)
        interaction.control(action, value, AnyView(label))
            .buttonStyle(.plain)
    }

    private var label: some View {
        let color = WidgetStyle.color(node.string("color") ?? "accent") ?? .accentColor
        let prominent = node.string("style") != "plain"
        let isOn = node.bool("isOn") ?? false
        return HStack(spacing: 4) {
            if node.type == "toggle" {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            } else if let symbol = node.string("symbol") {
                Image(systemName: WidgetStyle.symbolName(symbol))
            }
            if let title = node.string("title"), !title.isEmpty, node.bool("iconOnly") != true {
                Text(title).lineLimit(1)
            }
        }
        .font(.system(size: CGFloat(node.number("size") ?? 12), weight: .semibold))
        .foregroundStyle(prominent ? AnyShapeStyle(color) : AnyShapeStyle(.primary))
        .padding(.horizontal, prominent ? 10 : 0)
        .padding(.vertical, prominent ? 6 : 0)
        .frame(maxWidth: node.bool("fill") == true ? .infinity : nil)
        .background {
            if prominent {
                Capsule().fill(color.opacity(node.type == "toggle" && !isOn ? 0.1 : 0.18))
            }
        }
        .contentShape(Capsule())
    }
}

/// The card a widget shows when its script fails, times out or is disabled.
public struct AgentWidgetErrorView: View {
    let name: String
    let message: String
    let family: AgentWidgetFamily

    public init(name: String, message: String, family: AgentWidgetFamily) {
        self.name = name
        self.message = message
        self.family = family
    }

    public var body: some View {
        switch family {
        case .inline:
            Label(String(localized: "\(name) needs a fix", bundle: .module), systemImage: "exclamationmark.triangle")
        case .circular:
            Image(systemName: "exclamationmark.triangle").font(.title3)
        default:
            VStack(alignment: .leading, spacing: 4) {
                Label(name, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Text(message)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(family == .large ? 8 : 4)
                Spacer(minLength: 0)
                if family != .rectangular {
                    Text("Open cmux to fix it with an agent.", bundle: .module)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
#endif

#if canImport(SwiftUI)
/// The widget before the person has made one (or after the chosen one was deleted).
public struct AgentWidgetUnsetView: View {
    let family: AgentWidgetFamily

    public init(family: AgentWidgetFamily) {
        self.family = family
    }

    public var body: some View {
        switch family {
        case .inline:
            Label(String(localized: "Make a widget in cmux", bundle: .module), systemImage: "sparkles")
        case .circular:
            Image(systemName: "sparkles").font(.title2)
        case .rectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label(String(localized: "Agent Widget", bundle: .module), systemImage: "sparkles").font(.system(size: 13, weight: .semibold))
                Text("Describe one in cmux.", bundle: .module).font(.system(size: 12))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.tint)
                Spacer(minLength: 0)
                Text("Make a widget", bundle: .module)
                    .font(.system(size: 15, weight: .semibold))
                Text("Describe it in cmux and an agent builds it.", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
#endif
