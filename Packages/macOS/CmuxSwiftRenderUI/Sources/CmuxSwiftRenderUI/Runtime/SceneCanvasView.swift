import AppKit
import SwiftUI

/// What a `Canvas` node draws, decoded from its `content` prop (JSON).
///
/// `items` are drawn in order: a rectangle (`fill`, `stroke`, corner radius `r`)
/// and, when `text` is set, one line of text in the same box, cut to fit with
/// an ellipsis. `targets` are the parts that react to the pointer: the last one
/// under it wins. A target shows its `tip` card above itself while hovered,
/// sends a `tap` event with its `key` when clicked, and offers its `menu` on
/// right-click, sending `tap` with `key` and the item's `action`. VoiceOver
/// reads each target by its `label` (else its card's first line, else `key`).
struct SceneCanvasContent: Decodable, Equatable {
    struct Item: Decodable, Equatable {
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var r: Double?
        var fill: String?
        var stroke: String?
        var lineWidth: Double?
        var text: String?
        var size: Double?
        var weight: String?
        var color: String?
        var mono: Bool?
        var align: String?
    }

    struct TipLine: Decodable, Equatable {
        var text: String
        var size: Double?
        var weight: String?
        var color: String?
        var lines: Int?
        var top: Double?
    }

    struct MenuItem: Decodable, Equatable {
        var action: String
        var title: String
    }

    struct Target: Decodable, Equatable {
        var key: String
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var label: String?
        var cursor: String?
        var tip: [TipLine]?
        var menu: [MenuItem]?

        var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }

        /// What VoiceOver reads for this target.
        var spokenLabel: String {
            if let label, !label.isEmpty { return label }
            if let first = tip?.first?.text, !first.isEmpty { return first }
            return key
        }
    }

    var items: [Item] = []
    var targets: [Target] = []
    var tipFill: String?
    var tipBorder: String?

    static let empty = SceneCanvasContent()

    init(items: [Item] = [], targets: [Target] = [], tipFill: String? = nil, tipBorder: String? = nil) {
        self.items = items
        self.targets = targets
        self.tipFill = tipFill
        self.tipBorder = tipBorder
    }

    private enum CodingKeys: String, CodingKey { case items, targets, tipFill, tipBorder }

    /// A missing or null `items` or `targets` is empty, so drawing-only and
    /// targets-only content decode; a malformed one still fails the whole decode.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
        targets = try c.decodeIfPresent([Target].self, forKey: .targets) ?? []
        tipFill = try c.decodeIfPresent(String.self, forKey: .tipFill)
        tipBorder = try c.decodeIfPresent(String.self, forKey: .tipBorder)
    }

    /// The target under `point`: the last one listed, as it is drawn on top.
    func target(at point: CGPoint) -> Int? {
        targets.lastIndex { $0.rect.contains(point) }
    }
}

/// Decodes `content` once per change, not on every hover update, and keeps
/// at most ``maxItems`` items and ``maxTargets`` targets.
@MainActor
final class SceneCanvasCache {
    static let maxItems = 20_000
    static let maxTargets = 5_000

    private var json: String?
    private var decoded = SceneCanvasContent.empty
    /// How each label was cut to fit its box, so a redraw measures nothing.
    fileprivate var fitted: [FitKey: String] = [:]

    func content(for json: String?) -> SceneCanvasContent {
        guard json != self.json else { return decoded }
        self.json = json
        var content = json.flatMap { try? JSONDecoder().decode(SceneCanvasContent.self, from: Data($0.utf8)) } ?? .empty
        content.items = Array(content.items.prefix(Self.maxItems))
        content.targets = Array(content.targets.prefix(Self.maxTargets))
        decoded = content
        if fitted.count > 4 * Self.maxItems { fitted.removeAll() }
        return decoded
    }
}

fileprivate struct FitKey: Hashable {
    var text: String
    var width: Double
    var size: Double
    var weight: String?
    var mono: Bool
}

/// A `Canvas` node: any number of shapes and labels drawn in one view, with
/// hover cards, taps and menus resolved here from the pointer position. A large
/// sidebar built from one view per shape pays for every view on every
/// scroll-wheel and mouse event, because AppKit hit-tests the hosting view
/// several times per event; this costs one view.
struct SceneCanvasView: View {
    let node: SceneNode
    let sink: SceneEventSink
    /// Where the pointer is, not which target it was over: the target is
    /// looked up in the current content, so a content update under a resting
    /// pointer can't leave the card or menu on a different target.
    @State private var pointer: CGPoint?
    @State private var pointerIsPushed = false
    @State private var cache = SceneCanvasCache()

    private static let tipGap: CGFloat = 2

    var body: some View {
        let content = cache.content(for: node.string("content"))
        let hovered = pointer.flatMap { content.target(at: $0) }
        SceneCanvasDrawing(items: content.items, cache: cache)
            .equatable()
            .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case let .active(point): hover(point, in: content)
            case .ended: hover(nil, in: content)
            }
        }
        .onTapGesture(count: 1, coordinateSpace: .local) { point in
            guard let index = content.target(at: point) else { return }
            sink.send(node.id, "tap", ["key": content.targets[index].key])
        }
        .contextMenu {
            if let index = hovered, let menu = content.targets[index].menu {
                let key = content.targets[index].key
                ForEach(Array(menu.enumerated()), id: \.offset) { _, item in
                    Button(item.title) { sink.send(node.id, "tap", ["key": key, "action": item.action]) }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if let index = hovered, let tip = content.targets[index].tip, !tip.isEmpty {
                tipCard(tip, content: content)
                    .alignmentGuide(VerticalAlignment.top) { d in
                        d[.bottom] - (CGFloat(content.targets[index].y) - Self.tipGap)
                    }
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityChildren { accessibilityTargets(content) }
        .onDisappear { setPointer(false) }
    }

    private func hover(_ point: CGPoint?, in content: SceneCanvasContent) {
        if point != pointer { pointer = point }
        let index = point.flatMap { content.target(at: $0) }
        setPointer(index.map { content.targets[$0].cursor?.lowercased() == "pointer" } ?? false)
    }

    /// One element per target, in the drawing's place, so VoiceOver can reach
    /// what the pointer can: press sends the click, and each menu item is a
    /// named action sending the same `tap` the menu does.
    private func accessibilityTargets(_ content: SceneCanvasContent) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(content.targets.enumerated()), id: \.offset) { _, target in
                let key = target.key
                Color.clear
                    .frame(width: CGFloat(target.w), height: CGFloat(target.h))
                    .offset(x: CGFloat(target.x), y: CGFloat(target.y))
                    .accessibilityElement()
                    .accessibilityLabel(Text(target.spokenLabel))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { sink.send(node.id, "tap", ["key": key]) }
                    .modifier(SceneCanvasMenuActions(menu: target.menu ?? []) { action in
                        sink.send(node.id, "tap", ["key": key, "action": action])
                    })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func setPointer(_ on: Bool) {
        guard on != pointerIsPushed else { return }
        pointerIsPushed = on
        if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }

    private func tipCard(_ lines: [SceneCanvasContent.TipLine], content: SceneCanvasContent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.text)
                    .font(.system(size: CGFloat(line.size ?? 11), weight: dslFontWeight(line.weight) ?? .regular))
                    .foregroundColor(dslColor(line.color) ?? .primary)
                    .lineLimit(line.lines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, CGFloat(line.top ?? 0))
            }
        }
        .padding(8)
        .background(shape.fill(dslColor(content.tipFill) ?? Color(nsColor: .windowBackgroundColor)))
        .overlay(shape.stroke(dslColor(content.tipBorder) ?? .secondary.opacity(0.5), lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A target's menu items as named accessibility actions.
private struct SceneCanvasMenuActions: ViewModifier {
    let menu: [SceneCanvasContent.MenuItem]
    let send: (String) -> Void

    func body(content: Content) -> some View {
        menu.reduce(AnyView(content)) { view, item in
            AnyView(view.accessibilityAction(named: Text(item.title)) { send(item.action) })
        }
    }
}

/// The drawing alone, so that the pointer moving between targets (which
/// re-renders the canvas view for its card and cursor) doesn't redraw it.
private struct SceneCanvasDrawing: View, Equatable {
    let items: [SceneCanvasContent.Item]
    let cache: SceneCanvasCache

    nonisolated static func == (a: Self, b: Self) -> Bool { a.items == b.items }

    var body: some View {
        Canvas(rendersAsynchronously: false) { context, _ in
            for item in items { draw(item, in: &context) }
        }
    }

    private func draw(_ item: SceneCanvasContent.Item, in context: inout GraphicsContext) {
        let rect = CGRect(x: item.x, y: item.y, width: item.w, height: item.h)
        if item.fill != nil || item.stroke != nil {
            let path = (item.r ?? 0) > 0
                ? Path(roundedRect: rect, cornerRadius: CGFloat(item.r ?? 0), style: .continuous)
                : Path(rect)
            if let fill = dslColor(item.fill) { context.fill(path, with: .color(fill)) }
            if let stroke = dslColor(item.stroke) {
                context.stroke(path, with: .color(stroke), lineWidth: CGFloat(item.lineWidth ?? 1))
            }
        }
        guard let text = item.text, !text.isEmpty, rect.width > 0 else { return }
        let font = Font.system(
            size: CGFloat(item.size ?? 11),
            weight: dslFontWeight(item.weight) ?? .regular,
            design: item.mono == true ? .monospaced : .default
        )
        let color = dslColor(item.color) ?? .primary
        let resolved = fitted(item, text, width: rect.width, font: font, color: color, in: context)
        let (point, anchor): (CGPoint, UnitPoint) = switch item.align?.lowercased() {
        case "center": (CGPoint(x: rect.midX, y: rect.midY), .center)
        case "trailing": (CGPoint(x: rect.maxX, y: rect.midY), .trailing)
        default: (CGPoint(x: rect.minX, y: rect.midY), .leading)
        }
        context.drawLayer { layer in
            layer.clip(to: Path(rect))
            layer.draw(resolved, at: point, anchor: anchor)
        }
    }

    /// The text, or as much of it as fits `width` followed by an ellipsis;
    /// measured once per text, box and font.
    private func fitted(_ item: SceneCanvasContent.Item, _ text: String, width: CGFloat, font: Font, color: Color, in context: GraphicsContext) -> GraphicsContext.ResolvedText {
        let resolve = { (s: String) in context.resolve(Text(s).font(font).foregroundColor(color)) }
        let key = FitKey(text: text, width: Double(width), size: item.size ?? 11, weight: item.weight, mono: item.mono == true)
        if let cut = cache.fitted[key] { return resolve(cut) }
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        var cut = text
        if resolve(text).measure(in: unbounded).width > width {
            let characters = Array(text)
            var low = 0, high = characters.count
            while low < high {
                let mid = (low + high + 1) / 2
                if resolve(String(characters[..<mid]) + "…").measure(in: unbounded).width <= width { low = mid } else { high = mid - 1 }
            }
            cut = low == 0 ? "" : String(characters[..<low]) + "…"
        }
        cache.fitted[key] = cut
        return resolve(cut)
    }
}
