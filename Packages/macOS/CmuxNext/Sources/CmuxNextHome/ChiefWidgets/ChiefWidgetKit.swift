#if DEBUG
import AppKit

/// DEBUG ONLY (Chief Widgets Gallery): the few layout helpers the card views share. Plain AppKit
/// stacks and labels; every color comes from ``ChiefWidgetInk``.

@MainActor
func cwLabel(_ text: String, _ font: NSFont, _ color: NSColor, lines: Int = 1, selectable: Bool = false) -> NSTextField {
    let label = selectable ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    label.font = font
    label.textColor = color
    label.maximumNumberOfLines = lines
    label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    label.cell?.wraps = lines != 1
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    label.translatesAutoresizingMaskIntoConstraints = false
    return label
}

@MainActor
func cwStack(_ views: [NSView], _ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat,
             alignment: NSLayoutConstraint.Attribute? = nil, fill: Bool = false) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = orientation
    stack.spacing = spacing
    stack.alignment = alignment ?? (orientation == .horizontal ? .centerY : .leading)
    stack.distribution = fill && orientation == .horizontal ? .fillEqually : .fill
    stack.translatesAutoresizingMaskIntoConstraints = false
    if fill, orientation == .vertical {
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }
    stack.detachesHiddenViews = true
    return stack
}

@MainActor
func cwRowStack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView { cwStack(views, .horizontal, spacing: spacing) }

@MainActor
func cwColumn(_ views: [NSView], spacing: CGFloat, fill: Bool = true) -> NSStackView {
    cwStack(views, .vertical, spacing: spacing, fill: fill)
}

/// A flexible gap that pushes what follows to the trailing edge.
@MainActor
func cwSpacer() -> NSView {
    let view = NSView()
    view.translatesAutoresizingMaskIntoConstraints = false
    view.setContentHuggingPriority(.init(1), for: .horizontal)
    view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return view
}

@MainActor
func cwSymbol(_ name: String?, _ color: NSColor, size: CGFloat = 13, weight: NSFont.Weight = .medium) -> NSView {
    let view = NSImageView()
    view.translatesAutoresizingMaskIntoConstraints = false
    if let name, let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
        view.image = image.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }
    view.contentTintColor = color
    view.setContentHuggingPriority(.required, for: .horizontal)
    NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: size + 5), view.heightAnchor.constraint(equalToConstant: size + 3)])
    return view
}

/// A layer-backed fill with a continuous corner.
final class CWFill: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    var radius: CGFloat
    var stroke: NSColor?

    init(_ color: NSColor, radius: CGFloat, stroke: NSColor? = nil) {
        self.color = color
        self.radius = radius
        self.stroke = stroke
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = stroke == nil ? 0 : 1
        layer?.borderColor = stroke?.cgColor
    }
}

/// `content` inset by `padding` inside a ``CWFill``.
@MainActor
func cwBox(_ content: NSView, fill: NSColor, radius: CGFloat, padding: NSEdgeInsets, stroke: NSColor? = nil) -> CWFill {
    let box = CWFill(fill, radius: radius, stroke: stroke)
    content.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(content)
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: box.topAnchor, constant: padding.top),
        content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding.left),
        content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding.right),
        content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padding.bottom),
    ])
    return box
}

/// A small round status dot.
@MainActor
func cwDot(_ color: NSColor, size: CGFloat = 7) -> NSView {
    let dot = CWFill(color, radius: size / 2)
    NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: size), dot.heightAnchor.constraint(equalToConstant: size)])
    return dot
}

/// A hairline that stretches across its stack.
@MainActor
func cwHairline(_ ink: ChiefWidgetInk) -> NSView {
    let line = CWFill(ink.separator, radius: 0)
    line.heightAnchor.constraint(equalToConstant: 1).isActive = true
    return line
}

/// A view that runs `action` on a click anywhere in it.
final class CWClickArea: NSView {
    private let action: @MainActor () -> Void

    init(_ content: NSView, action: @escaping @MainActor () -> Void) {
        self.action = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
#endif
